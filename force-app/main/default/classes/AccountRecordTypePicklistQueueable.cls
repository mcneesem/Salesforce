// @description Makes the Pre-ABX value of Account.Account_Assignment_Method__c available on every unmanaged Account
//              record type. Each job handles one record type in its own transaction so every record type gets a
//              fresh callout budget; a final job re-reads each record type to confirm the value is present.
//              Callouts per assign job: one UI API GET (current values) and, when needed, one Metadata API
//              updateMetadata. A CalloutException (timeout) re-enqueues the same record type after a short delay,
//              up to MAX_ATTEMPTS.
public with sharing class AccountRecordTypePicklistQueueable implements Queueable, Database.AllowsCallouts
{
    // test w/ AccountRecordTypePicklistQueueableTest (100%)

    @TestVisible private static final String PICKLIST_FIELD = 'Account_Assignment_Method__c';
    @TestVisible private static final String TARGET_VALUE = 'Pre-ABX';
    @TestVisible private static final Integer MAX_ATTEMPTS = 3;
    @TestVisible private static final Integer MAX_CHAIN_DEPTH = 60;
    @TestVisible private static final String ASSIGN_METHOD_PREFIX = 'assign:';
    private static final Integer CALLOUT_TIMEOUT_MS = 60000;
    private static final Integer RETRY_DELAY_MINUTES = 1;
    private static final Integer HTTP_OK = 200;
    private static final Integer HTTP_SERVER_ERROR = 500;
    private static final String UI_API_PATH = '/services/data/v65.0/ui-api/object-info/Account/picklist-values/';

    @TestVisible private String sessionId;
    @TestVisible private List<RecordTypeRef> pending;
    @TestVisible private List<RecordTypeRef> completed;
    @TestVisible private Integer attempt;
    @TestVisible private Integer depth;
    @TestVisible private Boolean isVerifyPhase;
    @TestVisible private Integer delayMinutes;

    // @description Serializable snapshot of an Account record type carried between chained jobs.
    public class RecordTypeRef
    {
        public Id recordTypeId;
        public String developerName;
        public String label;
        public String description;
        public Boolean isActive;
    }

    // @description Current picklist values on a record type, as returned by the UI API.
    @TestVisible
    private class PicklistSnapshot
    {
        public List<String> values = new List<String>();
        public String defaultValue;
        public String errorMessage;
    }

    // @description Creates the first job of the chain.
    // @param sessionId API-enabled session Id captured in the synchronous transaction, because
    //        UserInfo.getSessionId() is not reliable inside async Apex.
    public AccountRecordTypePicklistQueueable( String sessionId )
    {
        this( sessionId, null, new List<RecordTypeRef>(), 0, 0, false, 0 );
    }

    // @description Creates a job with explicit chain state.
    // @param sessionId API-enabled session Id.
    // @param pending Record types still to process (null means query them).
    // @param completed Record types already assigned.
    // @param attempt Zero-based attempt counter for the current record type.
    // @param depth Chain depth, used by the depth guard.
    // @param isVerifyPhase True when this job only verifies the completed record types.
    // @param delayMinutes Minimum delay before this job runs.
    @TestVisible
    private AccountRecordTypePicklistQueueable(
        String sessionId,
        List<RecordTypeRef> pending,
        List<RecordTypeRef> completed,
        Integer attempt,
        Integer depth,
        Boolean isVerifyPhase,
        Integer delayMinutes
    )
    {
        this.sessionId = sessionId;
        this.pending = pending;
        this.completed = completed ?? new List<RecordTypeRef>();
        this.attempt = attempt ?? 0;
        this.depth = depth ?? 0;
        this.isVerifyPhase = isVerifyPhase ?? false;
        this.delayMinutes = delayMinutes ?? 0;
    }

    // @description Runs this job's unit of work and enqueues the next job in the chain, if any.
    // @param context Queueable context supplied by the platform.
    public void execute( QueueableContext context )
    {
        try
        {
            AccountRecordTypePicklistQueueable nextJob = runStep();
            if ( nextJob != null )
            {
                enqueue( nextJob );
            }
        }
        catch ( Exception exceptionRecord )
        {
            NSP_ErrorLogHandler.logException(
                AccountRecordTypePicklistQueueable.class.getName(),
                'execute',
                exceptionRecord
            );
        }
    }

    // @description Performs this job's unit of work. Error logging happens after the last callout of the step so
    //              no DML precedes a callout.
    // @return The job to enqueue next, or null when the chain is finished.
    @TestVisible
    private AccountRecordTypePicklistQueueable runStep()
    {
        AccountRecordTypePicklistQueueable nextJob = null;
        if ( depth > MAX_CHAIN_DEPTH )
        {
            NSP_ErrorLogHandler.logInfo(
                AccountRecordTypePicklistQueueable.class.getName(),
                'runStep',
                'Chain depth guard reached; stopping.'
            );
        }
        else
        {
            pending = pending ?? queryRecordTypes();
            if ( pending.isEmpty() )
            {
                NSP_ErrorLogHandler.logInfo(
                    AccountRecordTypePicklistQueueable.class.getName(),
                    'runStep',
                    'No unmanaged Account record types to process.'
                );
            }
            else if ( isVerifyPhase )
            {
                verifyAll();
            }
            else
            {
                nextJob = assignCurrentRecordType();
            }
        }
        return nextJob;
    }

    // @description Assigns the target value to the first pending record type and decides what runs next.
    // @return A retry job after a timeout, the next record type's job, the verification job, or null.
    private AccountRecordTypePicklistQueueable assignCurrentRecordType()
    {
        AccountRecordTypePicklistQueueable nextJob = null;
        RecordTypeRef currentRecordType = pending[0];
        Boolean isAssigned = false;
        Boolean isRetry = false;
        try
        {
            isAssigned = assignTargetValue( currentRecordType );
        }
        catch ( CalloutException calloutException )
        {
            if ( attempt + 1 < MAX_ATTEMPTS )
            {
                isRetry = true;
                nextJob = new AccountRecordTypePicklistQueueable(
                    sessionId, pending, completed, attempt + 1, depth + 1, false, RETRY_DELAY_MINUTES
                );
            }
            else
            {
                NSP_ErrorLogHandler.logException(
                    AccountRecordTypePicklistQueueable.class.getName(),
                    ASSIGN_METHOD_PREFIX + currentRecordType.developerName,
                    calloutException
                );
            }
        }
        catch ( Exception exceptionRecord )
        {
            NSP_ErrorLogHandler.logException(
                AccountRecordTypePicklistQueueable.class.getName(),
                ASSIGN_METHOD_PREFIX + currentRecordType.developerName,
                exceptionRecord
            );
        }

        if ( !isRetry )
        {
            nextJob = buildNextJob( currentRecordType, isAssigned );
        }
        return nextJob;
    }

    // @description Moves past the current record type.
    // @param currentRecordType The record type that was just processed.
    // @param isAssigned True when the record type now has the target value.
    // @return The job for the next record type, the verification job, or null when nothing was assigned.
    private AccountRecordTypePicklistQueueable buildNextJob( RecordTypeRef currentRecordType, Boolean isAssigned )
    {
        AccountRecordTypePicklistQueueable nextJob = null;
        List<RecordTypeRef> remainingRecordTypes = new List<RecordTypeRef>();
        for ( Integer index = 1; index < pending.size(); index++ )
        {
            remainingRecordTypes.add( pending[index] );
        }
        if ( isAssigned )
        {
            completed.add( currentRecordType );
        }

        if ( !remainingRecordTypes.isEmpty() )
        {
            nextJob = new AccountRecordTypePicklistQueueable(
                sessionId, remainingRecordTypes, completed, 0, depth + 1, false, 0
            );
        }
        else if ( !completed.isEmpty() )
        {
            nextJob = new AccountRecordTypePicklistQueueable(
                sessionId, completed, completed, 0, depth + 1, true, 0
            );
        }
        return nextJob;
    }

    // @description Enqueues a job, applying its retry delay when it has one.
    // @param job The job to enqueue.
    private static void enqueue( AccountRecordTypePicklistQueueable job )
    {
        if ( job.delayMinutes > 0 )
        {
            AsyncOptions options = new AsyncOptions();
            options.MinimumQueueableDelayInMinutes = job.delayMinutes;
            System.enqueueJob( job, options );
        }
        else
        {
            System.enqueueJob( job );
        }
    }

    // @description Queries the unmanaged Account record types.
    // @return Serializable references to those record types.
    private static List<RecordTypeRef> queryRecordTypes()
    {
        List<RecordTypeRef> recordTypeRefs = new List<RecordTypeRef>();
        for ( RecordType recordTypeRecord : [
            SELECT Id, DeveloperName, Name, Description, IsActive
            FROM RecordType
            WHERE SobjectType = 'Account' AND NamespacePrefix = null
            WITH USER_MODE
            ORDER BY DeveloperName
            LIMIT 200
        ] )
        {
            RecordTypeRef recordTypeRef = new RecordTypeRef();
            recordTypeRef.recordTypeId = recordTypeRecord.Id;
            recordTypeRef.developerName = recordTypeRecord.DeveloperName;
            recordTypeRef.label = recordTypeRecord.Name;
            recordTypeRef.description = recordTypeRecord.Description;
            recordTypeRef.isActive = recordTypeRecord.IsActive;
            recordTypeRefs.add( recordTypeRef );
        }
        return recordTypeRefs;
    }

    // @description Makes sure the record type has the target value, updating it through the Metadata API if not.
    //              Failures are logged after the last callout.
    // @param recordTypeRef The record type to update.
    // @return True when the record type has the target value afterwards.
    // @throws CalloutException on a timeout or a UI API server error, so the caller can retry.
    private Boolean assignTargetValue( RecordTypeRef recordTypeRef )
    {
        Boolean isAssigned = false;
        PicklistSnapshot snapshot = fetchPicklistValues( recordTypeRef );
        if ( String.isNotBlank( snapshot.errorMessage ) )
        {
            logAssignFailure( recordTypeRef, snapshot.errorMessage );
        }
        else if ( snapshot.values.contains( TARGET_VALUE ) )
        {
            isAssigned = true;
        }
        else
        {
            snapshot.values.add( TARGET_VALUE );
            String errorMessage = sendRecordTypeUpdate( recordTypeRef, buildRecordTypeMetadata( recordTypeRef, snapshot ) );
            isAssigned = String.isBlank( errorMessage );
            if ( !isAssigned )
            {
                logAssignFailure( recordTypeRef, errorMessage );
            }
        }
        return isAssigned;
    }

    // @description Builds the minimal Metadata API RecordType carrying only the one picklist.
    // @param recordTypeRef The record type being updated.
    // @param snapshot Current values plus the target value.
    // @return The RecordType metadata to send.
    private static MetadataService.RecordType buildRecordTypeMetadata( RecordTypeRef recordTypeRef, PicklistSnapshot snapshot )
    {
        MetadataService.PicklistValue[] picklistValues = new MetadataService.PicklistValue[]{};
        for ( String picklistValue : snapshot.values )
        {
            MetadataService.PicklistValue picklistValueMetadata = new MetadataService.PicklistValue();
            picklistValueMetadata.fullName = EncodingUtil.urlEncode( picklistValue, 'UTF-8' ).replace( '+', '%20' );
            picklistValueMetadata.default_x = picklistValue.equals( snapshot.defaultValue );
            picklistValues.add( picklistValueMetadata );
        }
        MetadataService.RecordTypePicklistValue recordTypePicklist = new MetadataService.RecordTypePicklistValue();
        recordTypePicklist.picklist = PICKLIST_FIELD;
        recordTypePicklist.values = picklistValues;

        MetadataService.RecordType recordTypeMetadata = new MetadataService.RecordType();
        recordTypeMetadata.fullName = 'Account.' + recordTypeRef.developerName;
        recordTypeMetadata.active = recordTypeRef.isActive;
        recordTypeMetadata.label = recordTypeRef.label;
        recordTypeMetadata.description = recordTypeRef.description;
        recordTypeMetadata.picklistValues = new MetadataService.RecordTypePicklistValue[]{ recordTypePicklist };
        return recordTypeMetadata;
    }

    // @description Sends the RecordType update through the Metadata API with a bounded timeout.
    // @param recordTypeRef The record type being updated.
    // @param recordTypeMetadata The metadata to send.
    // @return The error text when the update failed, otherwise null.
    private String sendRecordTypeUpdate( RecordTypeRef recordTypeRef, MetadataService.RecordType recordTypeMetadata )
    {
        String errorMessage = null;
        MetadataService.MetadataPort service = new MetadataService.MetadataPort();
        service.SessionHeader = new MetadataService.SessionHeader_element();
        service.SessionHeader.sessionId = sessionId;
        service.timeout_x = CALLOUT_TIMEOUT_MS;
        MetadataService.SaveResult[] saveResults = service.updateMetadata(
            new MetadataService.Metadata[]{ recordTypeMetadata }
        );
        if ( saveResults != null && !saveResults.isEmpty() && saveResults[0].success != true )
        {
            List<String> messages = new List<String>();
            for ( MetadataService.Error errorRecord : saveResults[0].errors ?? new MetadataService.Error[]{} )
            {
                messages.add( errorRecord.message );
            }
            errorMessage = 'updateMetadata failed for Account.' + recordTypeRef.developerName + ': ' + String.join( messages, '; ' );
        }
        return errorMessage;
    }

    // @description Reads the record type's current values for the picklist through the UI API.
    // @param recordTypeRef The record type to read.
    // @return Snapshot of the values, or a snapshot carrying an error message on a client error.
    // @throws CalloutException on a timeout or a 5xx response, so the caller can retry.
    private PicklistSnapshot fetchPicklistValues( RecordTypeRef recordTypeRef )
    {
        PicklistSnapshot snapshot = new PicklistSnapshot();
        HttpRequest request = new HttpRequest();
        request.setEndpoint(
            URL.getOrgDomainUrl().toExternalForm() + UI_API_PATH + recordTypeRef.recordTypeId + '/' + PICKLIST_FIELD
        );
        request.setMethod( 'GET' );
        request.setHeader( 'Authorization', 'Bearer ' + sessionId );
        request.setTimeout( CALLOUT_TIMEOUT_MS );
        HttpResponse response = new Http().send( request );

        Integer statusCode = response.getStatusCode();
        if ( statusCode >= HTTP_SERVER_ERROR )
        {
            throw new CalloutException( 'UI API returned ' + statusCode + ' for Account.' + recordTypeRef.developerName );
        }
        else if ( statusCode != HTTP_OK )
        {
            snapshot.errorMessage = 'UI API returned ' + statusCode + ' for Account.' + recordTypeRef.developerName;
        }
        else
        {
            populateSnapshot( snapshot, response.getBody() );
        }
        return snapshot;
    }

    // @description Copies the values and default from a UI API picklist response into the snapshot.
    // @param snapshot The snapshot to fill.
    // @param responseBody JSON body of the UI API response.
    private static void populateSnapshot( PicklistSnapshot snapshot, String responseBody )
    {
        Map<String, Object> body = (Map<String, Object>) JSON.deserializeUntyped( responseBody );
        if ( body.containsKey( 'values' ) )
        {
            for ( Object entry : (List<Object>) ( body.get( 'values' ) ?? new List<Object>() ) )
            {
                snapshot.values.add( (String) ( (Map<String, Object>) entry ).get( 'value' ) );
            }
        }
        if ( body.containsKey( 'defaultValue' ) )
        {
            Map<String, Object> defaultEntry = (Map<String, Object>) body.get( 'defaultValue' );
            snapshot.defaultValue = (String) defaultEntry?.get( 'value' );
        }
    }

    // @description Logs one assignment failure under the record type's own method name.
    // @param recordTypeRef The record type that failed.
    // @param errorMessage What went wrong.
    private static void logAssignFailure( RecordTypeRef recordTypeRef, String errorMessage )
    {
        NSP_ErrorLogHandler.logInfo(
            AccountRecordTypePicklistQueueable.class.getName(),
            ASSIGN_METHOD_PREFIX + recordTypeRef.developerName,
            errorMessage
        );
    }

    // @description Re-reads every completed record type and logs one entry listing those still missing the value.
    private void verifyAll()
    {
        List<String> problems = new List<String>();
        for ( RecordTypeRef recordTypeRef : pending )
        {
            try
            {
                PicklistSnapshot snapshot = fetchPicklistValues( recordTypeRef );
                if ( String.isNotBlank( snapshot.errorMessage ) )
                {
                    problems.add( recordTypeRef.developerName + ': ' + snapshot.errorMessage );
                }
                else if ( !snapshot.values.contains( TARGET_VALUE ) )
                {
                    problems.add( recordTypeRef.developerName + ': ' + TARGET_VALUE + ' missing' );
                }
            }
            catch ( Exception exceptionRecord )
            {
                problems.add( recordTypeRef.developerName + ': ' + exceptionRecord.getMessage() );
            }
        }
        if ( !problems.isEmpty() )
        {
            NSP_ErrorLogHandler.logInfo(
                AccountRecordTypePicklistQueueable.class.getName(),
                'verifyAll',
                'Verification failed - ' + String.join( problems, ' | ' )
            );
        }
    }
}
