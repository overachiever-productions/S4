/*




	.EXAMPLE: 
	Example using a "chained" call from / against @event_data already pulled (typically via other diagnostics) and then 
	passed in to dbo.aggregated_errorlog for aggregation and filtering. 
	
	```sql

	DECLARE @event_data xml;
	EXEC dbo.[extract_log_events]
		@start = N'2 weeks',
		@serialized_output = @event_data OUTPUT;

	EXEC admindb..aggregated_errorlog 
		@event_data = @event_data, 
		@top = 400, 
		@messages = N'-Database % originally suspended for snapshot backup % resumed in session %, -I/O was resumed on database%, -I/O is frozen on database%, -The database% is marked RESTORING and is in %'

	```


*/

USE [admindb];
GO

IF OBJECT_ID(N'dbo.[aggregated_errorlog]', N'P') IS NOT NULL
	DROP PROC dbo.[aggregated_errorlog];
GO

CREATE PROC dbo.[aggregated_errorlog]
	@event_data							xml				= NULL,
	@top								int				= 100,
	@start								datetime		= NULL, 
	@end								datetime		= NULL, 
	@messages							nvarchar(MAX)	= NULL,			-- EITHER: a) exact text to include or -exclude and/or b) {tokens} or {types-of} {errors} to include or -exclude. 
	@serialized_output					xml				= N'<default/>'	    OUTPUT		
AS
    SET NOCOUNT ON; 

	-- {{##COPYRIGHT}}
	
	SET @top = ISNULL(@top, 100);
	SET @messages = NULLIF(@messages, N'');

	CREATE TABLE #event_log_entries (
		[row_number] int IDENTITY(1,1) NOT NULL,
		[log_date] datetime NOT NULL,
		[process_info] sysname NOT NULL,
		[text] varchar(2048) NOT NULL, 
		[status] sysname NOT NULL
	);

	IF @event_data IS NULL BEGIN 
		EXEC dbo.[extract_log_events]
			@start = @start,
			@end = @end,
			@serialized_output = @event_data OUTPUT; 		
	END;

	INSERT INTO [#event_log_entries] ([log_date], [process_info], [text], [status])
	SELECT 
		 [log_date],
		 [process_info],
		 [text], 
		 N'' [status]
	FROM 
		dbo.[log_events_data](@event_data)
	ORDER BY 
		[row_id];

	/*---------------------------------------------------------------------------------------------------------------------------------------------------
	-- Explicitly Specified Messages:
	---------------------------------------------------------------------------------------------------------------------------------------------------*/
	IF @messages IS NOT NULL BEGIN

		CREATE TABLE #message_predicates(
			[row_id] int IDENTITY(1,1) NOT NULL,
			[message] nvarchar(MAX) NOT NULL, 
			[exclude] bit NOT NULL
		);

		INSERT INTO #message_predicates ([message], [exclude])
		SELECT 
			CASE WHEN [result] LIKE N'-%' THEN RIGHT([result], LEN([result]) -1) ELSE [result] END [message], 
			CASE WHEN [result] LIKE N'-%' THEN 1 ELSE 0 END [exclude]	
		FROM 
			dbo.[split_string](@messages, N',', 1);

		IF EXISTS (SELECT NULL FROM [#message_predicates] WHERE exclude = 0) BEGIN
			UPDATE [#event_log_entries]
			SET
				[status] = N'EXPLICIT_INCLUDE'
			WHERE
				EXISTS (
					SELECT NULL
					FROM [#message_predicates] [mp]
					WHERE [mp].[exclude] = 0 AND [#event_log_entries].[text] LIKE N'%' + [mp].[message] + N'%'
			);
		END;
		
		IF EXISTS (SELECT NULL FROM [#message_predicates] WHERE [exclude] = 1) BEGIN
			DELETE FROM [#event_log_entries]
			WHERE
				EXISTS (
					SELECT NULL
					FROM [#message_predicates] [mp]
					WHERE [mp].[exclude] = 1 AND [#event_log_entries].[text] LIKE N'%' + [mp].[message] + N'%'
			);
		END;
	END;

	/*---------------------------------------------------------------------------------------------------------------------------------------------------
	-- Remove Hard-Coded Noise: 
	---------------------------------------------------------------------------------------------------------------------------------------------------*/
	DELETE FROM [#event_log_entries] WHERE [status] <> N'EXPLICIT_INCLUDE' AND [text] LIKE N'RemoveStaleDbEntries: Cleanup of stale DB entries%'; -- https://www.notion.so/overachiever/Hybrid-BufferPool-2d85380af00e80be9cb8e1a26ea1f4ad?source=copy_link#2d85380af00e806ea6a9d5585cb4b93b

	/*---------------------------------------------------------------------------------------------------------------------------------------------------
	-- Remove Optional / Configured Noise:
	---------------------------------------------------------------------------------------------------------------------------------------------------*/
	-- hard-coded for now, but vNEXT will pull the 'pattern' / suffix for DB-restore-tests from dbo.options/dbo.settings. 
-- NOTE: once the equivalent of '%_s4test%' is pulled from dbo.settings, I can, probably, remove all of the distinct 'types' of statements below and simply DELETE any mention of that <suffix>?
	DELETE FROM [#event_log_entries] WHERE [status] <> N'EXPLICIT_INCLUDE' AND [text] LIKE N'Starting up database%_s4test%';
	DELETE FROM [#event_log_entries] WHERE [status] <> N'EXPLICIT_INCLUDE' AND [text] LIKE N'Restore is complete on database%_s4test%';
	DELETE FROM [#event_log_entries] WHERE [status] <> N'EXPLICIT_INCLUDE' AND [text] LIKE N'Setting database option SINGLE_USER to ON%_s4test%';
	DELETE FROM [#event_log_entries] WHERE [status] <> N'EXPLICIT_INCLUDE' AND [text] LIKE N'% transactions rolled % in database%_s4test%';  -- forward OR back 
	DELETE FROM [#event_log_entries] WHERE [status] <> N'EXPLICIT_INCLUDE' AND [text] LIKE N'CHECKDB for database %_s4test% finished without errors %';


-- TODO: need to create a 'set' of filters for {VSS_SNAPSHOT} or some similar 'token'. Which'll include these exclusions: 
	-- @messages = N'-Database % originally suspended for snapshot backup % resumed in session %, -I/O was resumed on database%, -I/O is frozen on database%'



-- TODO: hmmm: The database 'DRR_s4test' is marked RESTORING and is in a state that does not allow recovery to be run.
	-- seems like a PROBLEM to me - i.e., why can';t recovery be run? ... 

-- TODO: make sure I want to disable this ... i.e., in some cases this'll be a perf concern/issue ... 
	DELETE FROM [#event_log_entries] WHERE [status] <> N'EXPLICIT_INCLUDE' AND [text] LIKE N'Parallel redo is % for database%_s4test%';


	-- IF (SELECT some setting from dbo.settings FOR 'ignore service broker noise' exists) BEGIN 
	--	DELETE FROM [#event_log_entries] WHERE [status] <> N'EXPLICIT_INCLUDE' AND [text] LIKE N'The Service Broker endpoint is in disabled or stopped state.%';
	--		OR ... ... [started state/etc.]
	-- END;


	-- IF (SELECT some setting from dbo.settings FOR 'ignore xdesid noise' exists) BEGIN
	--	DELETE FROM [#event_log_entries] WHERE [status] <> N'EXPLICIT_INCLUDE' AND [text] LIKE N'Found abnormal XdesId %';
				--Found abnormal XdesId [118641192:0] on page [1:249786], slot 0, Max XdesId [118193832:0], forceStrip 0
				--	VERY, VERY little info on these via google.
				--		Gemini tends to think these are related to: replication, CDC, corruption, snapshot-isolation/version-store. 
				--		NONE of which are a GOOD THING(TM) to have go more or less unnoticed in the logs. 
				--	Teh Googlez: 
				--		https://www.google.com/search?q=sql+server+%22found+abnormal+XdesId%22&oq=sql+server+%22found+abnormal+XdesId%22&gs_lcrp=EgRlZGdlKgYIABBFGDkyBggAEEUYOTIKCAEQABiiBBiJBTIKCAIQABiABBiiBDIKCAMQABiiBBiJBTIKCAQQABiABBiiBDIKCAUQABiiBBiJBTIGCAYQRRhA0gEJMTQyNjRqMGoxqAIAsAIA&sourceid=chrome&ie=UTF-8
	-- END;

	/*---------------------------------------------------------------------------------------------------------------------------------------------------
	-- Collapse / Aggregate:
	---------------------------------------------------------------------------------------------------------------------------------------------------*/
	-- buffer pool scans: 
	-- Only, there are a number of 'causes' for these: https://learn.microsoft.com/en-us/troubleshoot/sql/database-engine/performance/buffer-pool-scan-runs-slowly-large-memory-machines
	--  ideally, I want these 'aggregated' by DBID and 'OperationType'. 
	--		that'd be dope ... vs just "lumping" all of these together
	--			e.g., I could easily collapse any/all instances of "Buffer Pool scane took % seconds: database ID %, command '%" down to just "Buffer Pool scan..." 
	--				but I lose a lot of precision there. 

	-- similar to the above, I need to 'aggregate' on these types of event-entries: 
	--		https://seangallardy.com/error-8474-state-11-17836-state-20-9642-state-3-and-your-companys-need-to-incessantly-scan-for-vulnerable-ports/ 
	--		i.e., i typically exclude these ANYHOW from most servers in terms of 'severity alerts' ... but need to aggregate on them here - to get a sense
	--			for how FREQUENT these are. a few typically = secops 


	
	UPDATE [#event_log_entries] SET [text] = N'Process ID X was killed by hostname Y...' WHERE [status] <> N'EXPLICIT_INCLUDE' AND [text] LIKE N'Process ID % was killed by hostname %';
	UPDATE [#event_log_entries] SET [text] = N'There have been X misaligned log IOs which required falling back to synchronous IO...' WHERE [status] <> N'EXPLICIT_INCLUDE' AND [text] LIKE N'There have been % misaligned log IOs which required falling back to synchronous IO%';

	-- https://dba.stackexchange.com/questions/64470/bobmgrgetbuf-sort-big-output-buffer-write-not-complete-after-60-seconds
	UPDATE [#event_log_entries] SET [text] = N'SQL Server has encountered X occurance(s) of I/O requests taking longer than Y seconds' WHERE [status] <> N'EXPLICIT_INCLUDE' AND [text] LIKE N'SQL Server has encountered % occurance(s) of I/O requests taking longer than % seconds%';


	/*---------------------------------------------------------------------------------------------------------------------------------------------------
	-- Project or Return:
	---------------------------------------------------------------------------------------------------------------------------------------------------*/
	IF (SELECT dbo.is_xml_empty(@serialized_output)) = 1 BEGIN
		
		SELECT @serialized_output = (
			SELECT TOP(@top)
				COUNT(*) [@count],
				[text] [*]
			FROM 
				[#event_log_entries]
			GROUP BY 
				[text]
			ORDER BY 
				COUNT(*) DESC
			FOR XML PATH(N'entry'), ROOT(N'entries'), TYPE
		);

		RETURN 0;
	END;

	SELECT TOP(@top)
		COUNT(*) [count],
		[text] [entry] 
	FROM 
		[#event_log_entries]
	GROUP BY 
		[text]
	ORDER BY 
		COUNT(*) DESC;

	RETURN 0;
GO