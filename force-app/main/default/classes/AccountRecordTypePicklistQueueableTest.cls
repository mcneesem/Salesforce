@isTest
private class AccountRecordTypePicklistQueueableTest
{
    private static final String SESSION_ID = 'test-session';
    private static final String CLASS_NAME = AccountRecordTypePicklistQueueable.class.getName();
    private static final String UI_BODY_WITHOUT_TARGET =
        '{"defaultValue":{"value":"Alpha"},"values":[{"value":"Alpha"},{"value":"Beta Gamma"}]}';
    private static final String UI_BODY_WITH_TARGET =
        '{"defaultValue":null,"values":[{"value":"Alpha"},{"value":"Pre-ABX"}]}';

    private class UiApiMock implements HttpCalloutMock
    {
        public Integer statusCode = 200;
        public String body;
        public Boolean isTimeout = false;
        public Integer requestCount = 0;
        public String lastEndpoint;
        public String lastAuthorization;

        public HTTPResponse respond( HTTPRequest request )
        {
            requestCount++;
            lastEndpoint = request.getEndpoint();
            lastAuthorization = request.getHeader( 'Authorization' );
            if ( isTimeout )
            {
                throw new CalloutException( 'Read timed out' );
            }
            HTTPResponse response = new HTTPResponse();
            response.setStatusCode( statusCode );
            response.setBody( body );
            return response;
        }
    }

    private class MetadataMock implements WebServiceMock
    {
        public Boolean isSuccess = true;
        public Boolean hasErrorDetails = true;
        public List<MetadataService.Metadata> capturedMetadata = new List<MetadataService.Metadata>();

        public void doInvoke(
            Object stub, Object request, Map<String, Object> response, String endpoint,
            String soapAction, String requestName, String responseNS, String responseName, String responseType
        )
        {
            MetadataService.updateMetadata_element updateRequest = (MetadataService.updateMetadata_element) request;
            capturedMetadata.addAll( updateRequest.metadata );
            MetadataService.SaveResult saveResult = new MetadataService.SaveResult();
            saveResult.success = isSuccess;
            if ( !isSuccess && hasErrorDetails )
            {
                MetadataService.Error errorRecord = new MetadataService.Error();
                errorRecord.message = 'value not active';
                saveResult.errors = new MetadataService.Error[]{ errorRecord };
            }
            MetadataService.updateMetadataResponse_element responseElement = new MetadataService.updateMetadataResponse_element();
            responseElement.result = new MetadataService.SaveResult[]{ saveResult };
            response.put( 'response_x', responseElement );
        }
    }

    @TestSetup
    private static void setUpTestData()
    {
        NSP_TestDataFactory.createSObject( new User(), true );
    }

    private static UiApiMock mockUiApi( String body )
    {
        UiApiMock uiApiMock = new UiApiMock();
        uiApiMock.body = body;
        Test.setMock( HttpCalloutMock.class, uiApiMock );
        return uiApiMock;
    }

    private static MetadataMock mockMetadataApi()
    {
        MetadataMock metadataMock = new MetadataMock();
        Test.setMock( WebServiceMock.class, metadataMock );
        return metadataMock;
    }

    private static AccountRecordTypePicklistQueueable.RecordTypeRef buildRecordTypeRef( String developerName )
    {
        AccountRecordTypePicklistQueueable.RecordTypeRef recordTypeRef = new AccountRecordTypePicklistQueueable.RecordTypeRef();
        recordTypeRef.recordTypeId = '012000000000001AAA';
        recordTypeRef.developerName = developerName;
        recordTypeRef.label = developerName + ' Label';
        recordTypeRef.description = 'Test record type';
        recordTypeRef.isActive = true;
        return recordTypeRef;
    }

    private static AccountRecordTypePicklistQueueable buildJob( List<String> developerNames, Integer attempt, Boolean isVerifyPhase )
    {
        List<AccountRecordTypePicklistQueueable.RecordTypeRef> recordTypeRefs = new List<AccountRecordTypePicklistQueueable.RecordTypeRef>();
        for ( String developerName : developerNames )
        {
            recordTypeRefs.add( buildRecordTypeRef( developerName ) );
        }
        return new AccountRecordTypePicklistQueueable(
            SESSION_ID, recordTypeRefs, new List<AccountRecordTypePicklistQueueable.RecordTypeRef>(), attempt, 0, isVerifyPhase, 0
        );
    }

    private static List<NSP_Error_Log__c> queryLogs( String methodName )
    {
        return [
            SELECT NSP_Method__c, NSP_Description__c
            FROM NSP_Error_Log__c
            WHERE NSP_Class__c = :CLASS_NAME AND NSP_Method__c = :methodName
            LIMIT 50
        ];
    }

    private static Integer countQueueableJobs()
    {
        return [
            SELECT COUNT()
            FROM AsyncApexJob
            WHERE ApexClass.Name = :CLASS_NAME AND JobType = 'Queueable'
        ];
    }

    @isTest
    private static void testRunStep_ValueMissing_AppendsTargetValue()
    {
        UiApiMock uiApiMock = mockUiApi( UI_BODY_WITHOUT_TARGET );
        MetadataMock metadataMock = mockMetadataApi();
        AccountRecordTypePicklistQueueable job = buildJob( new List<String>{ 'NSP_Client' }, 0, false );

        Test.startTest();
        AccountRecordTypePicklistQueueable nextJob = job.runStep();
        Test.stopTest();

        Assert.areEqual( 1, metadataMock.capturedMetadata.size(), 'One RecordType update should be sent' );
        MetadataService.RecordType sentRecordType = (MetadataService.RecordType) metadataMock.capturedMetadata[0];
        Assert.areEqual( 'Account.NSP_Client', sentRecordType.fullName, 'Full name should target the Account record type' );
        Assert.areEqual( 1, sentRecordType.picklistValues.size(), 'Only the one picklist should be sent' );
        Assert.areEqual( 'Account_Assignment_Method__c', sentRecordType.picklistValues[0].picklist, 'Picklist field should match' );
        List<MetadataService.PicklistValue> sentValues = sentRecordType.picklistValues[0].values;
        Assert.areEqual( 3, sentValues.size(), 'Existing two values plus Pre-ABX expected' );
        Assert.areEqual( 'Alpha', sentValues[0].fullName, 'Existing value should be preserved' );
        Assert.isTrue( sentValues[0].default_x, 'Existing default should be preserved' );
        Assert.areEqual( 'Beta%20Gamma', sentValues[1].fullName, 'Spaces should be percent-encoded' );
        Assert.isFalse( sentValues[1].default_x, 'Non-default value should not be default' );
        Assert.areEqual( 'Pre-ABX', sentValues[2].fullName, 'Pre-ABX should be appended' );
        Assert.isTrue( uiApiMock.lastEndpoint.endsWith( '/012000000000001AAA/Account_Assignment_Method__c' ), 'UI API endpoint should target the record type and field' );
        Assert.areEqual( 'Bearer ' + SESSION_ID, uiApiMock.lastAuthorization, 'Session Id should be sent as bearer token' );
        Assert.isNotNull( nextJob, 'A verification job should follow the last record type' );
        Assert.isTrue( nextJob.isVerifyPhase, 'Next job should be the verification phase' );
        Assert.areEqual( 1, nextJob.pending.size(), 'Verification should cover the completed record type' );
    }

    @isTest
    private static void testRunStep_ValueAlreadyPresent_SkipsUpdate()
    {
        mockUiApi( UI_BODY_WITH_TARGET );
        MetadataMock metadataMock = mockMetadataApi();
        AccountRecordTypePicklistQueueable job = buildJob( new List<String>{ 'NSP_Client' }, 0, false );

        Test.startTest();
        AccountRecordTypePicklistQueueable nextJob = job.runStep();
        Test.stopTest();

        Assert.areEqual( 0, metadataMock.capturedMetadata.size(), 'No update should be sent when the value is present' );
        Assert.isTrue( nextJob.isVerifyPhase, 'Skipped record type still counts as completed and gets verified' );
    }

    @isTest
    private static void testRunStep_ResponseWithoutValues_SendsOnlyTargetValue()
    {
        mockUiApi( '{}' );
        MetadataMock metadataMock = mockMetadataApi();
        AccountRecordTypePicklistQueueable job = buildJob( new List<String>{ 'NSP_Client' }, 0, false );

        Test.startTest();
        job.runStep();
        Test.stopTest();

        Assert.areEqual( 1, metadataMock.capturedMetadata.size(), 'One RecordType update should be sent' );
        MetadataService.RecordType sentRecordType = (MetadataService.RecordType) metadataMock.capturedMetadata[0];
        Assert.areEqual( 1, sentRecordType.picklistValues[0].values.size(), 'Only Pre-ABX should be sent' );
        Assert.isFalse( sentRecordType.picklistValues[0].values[0].default_x, 'Pre-ABX should not become the default' );
    }

    @isTest
    private static void testRunStep_MoreRecordTypesRemain_ChainsToNextRecordType()
    {
        mockUiApi( UI_BODY_WITH_TARGET );
        AccountRecordTypePicklistQueueable job = buildJob( new List<String>{ 'NSP_Client', 'NSP_Partner_Client' }, 0, false );

        Test.startTest();
        AccountRecordTypePicklistQueueable nextJob = job.runStep();
        Test.stopTest();

        Assert.isFalse( nextJob.isVerifyPhase, 'Assignment phase should continue' );
        Assert.areEqual( 1, nextJob.pending.size(), 'One record type should remain' );
        Assert.areEqual( 'NSP_Partner_Client', nextJob.pending[0].developerName, 'Second record type should be next' );
        Assert.areEqual( 1, nextJob.completed.size(), 'First record type should be completed' );
        Assert.areEqual( 0, nextJob.attempt, 'Attempt counter should reset' );
        Assert.areEqual( 1, nextJob.depth, 'Depth should increment' );
    }

    @isTest
    private static void testRunStep_ManyRecordTypes_CarriesRemainderForward()
    {
        mockUiApi( UI_BODY_WITH_TARGET );
        List<String> developerNames = new List<String>();
        for ( Integer index = 0; index < 251; index++ )
        {
            developerNames.add( 'Bulk_Record_Type_' + index );
        }
        AccountRecordTypePicklistQueueable job = buildJob( developerNames, 0, false );

        Test.startTest();
        AccountRecordTypePicklistQueueable nextJob = job.runStep();
        Test.stopTest();

        Assert.areEqual( 250, nextJob.pending.size(), 'All but the processed record type should carry forward' );
        Assert.areEqual( 'Bulk_Record_Type_1', nextJob.pending[0].developerName, 'Order should be preserved' );
        Assert.areEqual( 1, nextJob.completed.size(), 'Only the processed record type should be completed' );
    }

    @isTest
    private static void testRunStep_CalloutTimeout_ReenqueuesWithDelay()
    {
        UiApiMock uiApiMock = mockUiApi( null );
        uiApiMock.isTimeout = true;
        AccountRecordTypePicklistQueueable job = buildJob( new List<String>{ 'NSP_Client' }, 0, false );

        Test.startTest();
        AccountRecordTypePicklistQueueable nextJob = job.runStep();
        Test.stopTest();

        Assert.isNotNull( nextJob, 'A retry job should be returned' );
        Assert.areEqual( 1, nextJob.attempt, 'Attempt counter should increment' );
        Assert.areEqual( 1, nextJob.delayMinutes, 'Retry should be delayed' );
        Assert.areEqual( 1, nextJob.pending.size(), 'Same record type should be retried' );
        Assert.areEqual( 0, nextJob.completed.size(), 'Nothing should be completed' );
    }

    @isTest
    private static void testRunStep_ServerError_ReenqueuesWithDelay()
    {
        UiApiMock uiApiMock = mockUiApi( '{}' );
        uiApiMock.statusCode = 503;
        AccountRecordTypePicklistQueueable job = buildJob( new List<String>{ 'NSP_Client' }, 0, false );

        Test.startTest();
        AccountRecordTypePicklistQueueable nextJob = job.runStep();
        Test.stopTest();

        Assert.areEqual( 1, nextJob.attempt, 'A 5xx response should be retried like a timeout' );
        Assert.areEqual( 1, nextJob.delayMinutes, 'Retry should be delayed' );
    }

    @isTest
    private static void testRunStep_RetriesExhausted_LogsAndStops()
    {
        UiApiMock uiApiMock = mockUiApi( null );
        uiApiMock.isTimeout = true;
        AccountRecordTypePicklistQueueable job = buildJob(
            new List<String>{ 'NSP_Client' }, AccountRecordTypePicklistQueueable.MAX_ATTEMPTS - 1, false
        );

        Test.startTest();
        AccountRecordTypePicklistQueueable nextJob = job.runStep();
        Test.stopTest();

        Assert.isNull( nextJob, 'No further job when the only record type failed permanently' );
        Assert.areEqual( 1, queryLogs( 'assign:NSP_Client' ).size(), 'Failure should be logged' );
    }

    @isTest
    private static void testRunStep_MetadataUpdateFails_LogsAndContinues()
    {
        mockUiApi( UI_BODY_WITHOUT_TARGET );
        MetadataMock metadataMock = mockMetadataApi();
        metadataMock.isSuccess = false;
        AccountRecordTypePicklistQueueable job = buildJob( new List<String>{ 'NSP_Client', 'NSP_Partner_Client' }, 0, false );

        Test.startTest();
        AccountRecordTypePicklistQueueable nextJob = job.runStep();
        Test.stopTest();

        Assert.areEqual( 1, nextJob.pending.size(), 'Chain should move on to the next record type' );
        Assert.areEqual( 0, nextJob.completed.size(), 'Failed record type should not be marked completed' );
        List<NSP_Error_Log__c> logs = queryLogs( 'assign:NSP_Client' );
        Assert.areEqual( 1, logs.size(), 'Update failure should be logged' );
        Assert.isTrue( logs[0].NSP_Description__c.contains( 'value not active' ), 'Log should carry the API error message' );
    }

    @isTest
    private static void testRunStep_MetadataUpdateFailsWithoutDetails_LogsFailure()
    {
        mockUiApi( UI_BODY_WITHOUT_TARGET );
        MetadataMock metadataMock = mockMetadataApi();
        metadataMock.isSuccess = false;
        metadataMock.hasErrorDetails = false;
        AccountRecordTypePicklistQueueable job = buildJob( new List<String>{ 'NSP_Client' }, 0, false );

        Test.startTest();
        AccountRecordTypePicklistQueueable nextJob = job.runStep();
        Test.stopTest();

        Assert.isNull( nextJob, 'Nothing was assigned, so there is nothing to verify' );
        Assert.areEqual( 1, queryLogs( 'assign:NSP_Client' ).size(), 'Failure without details should still be logged' );
    }

    @isTest
    private static void testRunStep_UiApiClientError_DoesNotRetry()
    {
        UiApiMock uiApiMock = mockUiApi( '[]' );
        uiApiMock.statusCode = 404;
        AccountRecordTypePicklistQueueable job = buildJob( new List<String>{ 'NSP_Client' }, 0, false );

        Test.startTest();
        AccountRecordTypePicklistQueueable nextJob = job.runStep();
        Test.stopTest();

        Assert.isNull( nextJob, 'A 404 is not transient and should not be retried' );
        Assert.areEqual( 1, queryLogs( 'assign:NSP_Client' ).size(), '404 should be logged' );
    }

    @isTest
    private static void testRunStep_InvalidJsonResponse_LogsAndStops()
    {
        mockUiApi( 'not json' );
        AccountRecordTypePicklistQueueable job = buildJob( new List<String>{ 'NSP_Client' }, 0, false );

        Test.startTest();
        AccountRecordTypePicklistQueueable nextJob = job.runStep();
        Test.stopTest();

        Assert.isNull( nextJob, 'An unparseable response should not leave anything to verify' );
        Assert.areEqual( 1, queryLogs( 'assign:NSP_Client' ).size(), 'Parse failure should be logged' );
    }

    @isTest
    private static void testRunStep_VerifyPhaseValueMissing_LogsProblem()
    {
        mockUiApi( UI_BODY_WITHOUT_TARGET );
        AccountRecordTypePicklistQueueable job = buildJob( new List<String>{ 'NSP_Client' }, 0, true );

        Test.startTest();
        AccountRecordTypePicklistQueueable nextJob = job.runStep();
        Test.stopTest();

        Assert.isNull( nextJob, 'Verification is the end of the chain' );
        List<NSP_Error_Log__c> logs = queryLogs( 'verifyAll' );
        Assert.areEqual( 1, logs.size(), 'Missing value should be logged' );
        Assert.isTrue( logs[0].NSP_Description__c.contains( 'NSP_Client' ), 'Log should name the record type' );
    }

    @isTest
    private static void testRunStep_VerifyPhaseValuePresent_LogsNothing()
    {
        mockUiApi( UI_BODY_WITH_TARGET );
        AccountRecordTypePicklistQueueable job = buildJob( new List<String>{ 'NSP_Client' }, 0, true );

        Test.startTest();
        AccountRecordTypePicklistQueueable nextJob = job.runStep();
        Test.stopTest();

        Assert.isNull( nextJob, 'Verification is the end of the chain' );
        Assert.areEqual( 0, queryLogs( 'verifyAll' ).size(), 'Nothing should be logged on success' );
    }

    @isTest
    private static void testRunStep_VerifyPhaseClientError_LogsProblem()
    {
        UiApiMock uiApiMock = mockUiApi( '[]' );
        uiApiMock.statusCode = 404;
        AccountRecordTypePicklistQueueable job = buildJob( new List<String>{ 'NSP_Client' }, 0, true );

        Test.startTest();
        job.runStep();
        Test.stopTest();

        List<NSP_Error_Log__c> logs = queryLogs( 'verifyAll' );
        Assert.areEqual( 1, logs.size(), 'A failed read should be logged' );
        Assert.isTrue( logs[0].NSP_Description__c.contains( '404' ), 'Log should carry the status code' );
    }

    @isTest
    private static void testRunStep_VerifyPhaseTimeout_LogsProblem()
    {
        UiApiMock uiApiMock = mockUiApi( null );
        uiApiMock.isTimeout = true;
        AccountRecordTypePicklistQueueable job = buildJob( new List<String>{ 'NSP_Client' }, 0, true );

        Test.startTest();
        job.runStep();
        Test.stopTest();

        List<NSP_Error_Log__c> logs = queryLogs( 'verifyAll' );
        Assert.areEqual( 1, logs.size(), 'A timed-out read should be logged' );
        Assert.isTrue( logs[0].NSP_Description__c.contains( 'Read timed out' ), 'Log should carry the exception message' );
    }

    @isTest
    private static void testRunStep_DepthExceeded_StopsAndLogs()
    {
        AccountRecordTypePicklistQueueable job = buildJob( new List<String>{ 'NSP_Client' }, 0, false );
        job.depth = AccountRecordTypePicklistQueueable.MAX_CHAIN_DEPTH + 1;

        Test.startTest();
        AccountRecordTypePicklistQueueable nextJob = job.runStep();
        Test.stopTest();

        Assert.isNull( nextJob, 'Chain should stop at the depth guard' );
        Assert.areEqual( 1, queryLogs( 'runStep' ).size(), 'Depth guard should be logged' );
    }

    @isTest
    private static void testRunStep_EmptyPending_LogsAndStops()
    {
        AccountRecordTypePicklistQueueable job = buildJob( new List<String>(), 0, false );

        Test.startTest();
        AccountRecordTypePicklistQueueable nextJob = job.runStep();
        Test.stopTest();

        Assert.isNull( nextJob, 'Nothing to process means no further job' );
        Assert.areEqual( 1, queryLogs( 'runStep' ).size(), 'The empty chain should be logged' );
    }

    @isTest
    private static void testRunStep_NullPending_QueriesAccountRecordTypes()
    {
        mockUiApi( UI_BODY_WITH_TARGET );
        Integer expectedCount = [
            SELECT COUNT()
            FROM RecordType
            WHERE SobjectType = 'Account' AND NamespacePrefix = null
        ];
        AccountRecordTypePicklistQueueable job = new AccountRecordTypePicklistQueueable( SESSION_ID );

        Test.startTest();
        job.runStep();
        Test.stopTest();

        Assert.areEqual( expectedCount, job.pending.size(), 'Pending should hold every unmanaged Account record type' );
    }

    @isTest
    private static void testExecute_RecordTypePending_EnqueuesVerificationJob()
    {
        mockUiApi( UI_BODY_WITH_TARGET );
        AccountRecordTypePicklistQueueable job = buildJob( new List<String>{ 'NSP_Client' }, 0, false );

        Test.startTest();
        job.execute( null );
        Test.stopTest();

        Assert.isTrue( countQueueableJobs() >= 1, 'The verification job should be enqueued' );
    }

    @isTest
    private static void testExecute_TimeoutRetry_EnqueuesDelayedJob()
    {
        UiApiMock uiApiMock = mockUiApi( null );
        uiApiMock.isTimeout = true;
        AccountRecordTypePicklistQueueable job = buildJob( new List<String>{ 'NSP_Client' }, 0, false );

        Test.startTest();
        job.execute( null );
        Test.stopTest();

        Assert.isTrue( countQueueableJobs() >= 1, 'The delayed retry job should be enqueued' );
    }

    @isTest
    private static void testExecute_NullRecordTypeEntry_LogsExecuteFailure()
    {
        mockUiApi( UI_BODY_WITH_TARGET );
        AccountRecordTypePicklistQueueable job = buildJob( new List<String>(), 0, false );
        job.pending = new List<AccountRecordTypePicklistQueueable.RecordTypeRef>{ null };

        Test.startTest();
        job.execute( null );
        Test.stopTest();

        Assert.areEqual( 1, queryLogs( 'execute' ).size(), 'An unexpected failure should be logged by execute' );
    }

    @isTest
    private static void testRunStep_RunAsAdministrator_AppendsTargetValue()
    {
        List<User> testUsers = [
            SELECT Id
            FROM User
            WHERE Username LIKE 'uniqueName@test%'
            LIMIT 1
        ];
        Assert.areEqual( 1, testUsers.size(), 'Test setup should have created the user' );
        mockUiApi( UI_BODY_WITHOUT_TARGET );
        MetadataMock metadataMock = mockMetadataApi();
        AccountRecordTypePicklistQueueable job = buildJob( new List<String>{ 'NSP_Client' }, 0, false );
        AccountRecordTypePicklistQueueable nextJob;

        Test.startTest();
        System.runAs( testUsers[0] )
        {
            nextJob = job.runStep();
        }
        Test.stopTest();

        Assert.areEqual( 1, metadataMock.capturedMetadata.size(), 'The update should be sent as the running user' );
        Assert.isTrue( nextJob.isVerifyPhase, 'The chain should proceed to verification' );
    }

    @isTest
    private static void testDoRecordTypePicklistValues_HookCalled_EnqueuesFirstJob()
    {
        mockUiApi( UI_BODY_WITH_TARGET );

        Test.startTest();
        NSP_PrepSandbox.doRecordTypePicklistValues();
        Test.stopTest();

        Assert.isTrue( countQueueableJobs() >= 1, 'The hook should enqueue the first job' );
    }
}
