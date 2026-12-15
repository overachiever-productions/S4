/*

	THE PATH TO SQLMONITOR.ing

		ALL sqlmonitor.ing sprocs should: 
			optimize for code in the form of 
				1. "dump to screen" (xml is fine)
				2. need the ability to persist to table (always). 
		WORKFLOWS with all sqlmonitor.ing sprocs will be: 
			1. Run / Execute - in the sense of "persist to table". 
			2. run comparisons of before vs now via XML comparisons/'views'/whatzits. 
			3. send email alerts on key details AND anything deserving attention. 


	ADDITIONAL TASKS: 
	
		dbo.server_startup
			send an email each time sql server agent starts during busienss hours? 			

		dbo.database_health 
			- table_sizes 								[monolithic]  - obviously ... store these, don't send. instead ... i'll need to (eventually) vector and watch for any BIG sizing changes/growth (or deletes?)
			- database_details							[monolithic]
				including ALL smells...  
			- IDENTITY used %	(smell)					[not implemented]
			- The Seven Sets 							[not weaponized (for sqlmonitor.ing) yet] ... report on ... all? problems? Or, at least: STORE all probelms. 

		dbo.database_performance 
			- query-store top N by x, y, and z			[not implemented]
				ditto for sys.dm_exec_query_stats...	[not implemented]
			- CPU, RAM, and IO by database...			[monolithic - needs tweaks]
				NOTE: I'm already tracking this in server_performance - which makes MORE sense... 


	MISCELANEOUS STUFF I DON'T YET QUITE KNOW WHERE TO ADD: 
		- checks on replication (server_details to see if ... its enabled? ... then perf/database-health? server health?)

		- CDC ... enabled on dbs... but how's the latency? what about ERRORS? 

		-- Resource GOV ... any issues?

		-- SERVICE Broker - errors? latency? 

		-- FTI ... any problems/issues? 



	FODDER:
		There's some good stuff here: 
			https://www.mssqltips.com/sqlservertip/7974/dmv-comparison-sql-server-2019-vs-azure-sql-database/


*/

USE [admindb];
GO

IF OBJECT_ID(N'dbo.[health_data]', N'U') IS NULL BEGIN
	CREATE TABLE dbo.[health_data] (
		[row_id] int IDENTITY(1,1) NOT NULL,
		[check_date] datetime NOT NULL DEFAULT GETDATE(),
		[check_type] sysname NOT NULL, 
		[snapshot] xml NOT NULL, 
		CONSTRAINT PK_healt_data PRIMARY KEY CLUSTERED ([row_id])
	)
	WITH (DATA_COMPRESSION = PAGE);
END;

IF OBJECT_ID(N'dbo.[server_details]', N'P') IS NOT NULL
	DROP PROC dbo.[server_details];
GO

CREATE PROC dbo.[server_details]
	
AS
    SET NOCOUNT ON; 

	-- {{##COPYRIGHT}}

	DECLARE @healthCheckStart datetime = GETDATE();
	DECLARE @caller sysname = (SELECT [program_name] FROM sys.[dm_exec_sessions] WHERE [session_id] = @@SPID);
	DECLARE @lastHealthCheck datetime = ISNULL((SELECT CAST([setting_value] AS date) FROM dbo.[settings] WHERE [setting_key] = N'server_health.last_check'), DATEADD(DAY, -14, GETDATE()));

	/*---------------------------------------------------------------------------------------------------------------------------------------------------
	-- Results Management / Serialization:
	---------------------------------------------------------------------------------------------------------------------------------------------------*/
	DECLARE @nodeData xml;
	
	CREATE TABLE #keyed (
		[row_id] int IDENTITY(1,1) NOT NULL, 
		[key] sysname NOT NULL, 
		[data] xml NOT NULL 
	);

	/*---------------------------------------------------------------------------------------------------------------------------------------------------
	-- Context
	---------------------------------------------------------------------------------------------------------------------------------------------------*/
	DECLARE @adminDbVersion sysname = (SELECT TOP 1 [version_number] FROM dbo.[version_history] ORDER BY [deployed] DESC);

	WITH core AS (
		SELECT 
			@@SERVERNAME [server_name],
			CAST(SERVERPROPERTY(N'ComputerNamePhysicalNetBIOS') AS sysname) [host_name],  -- TODO: server_name <> host_name = smell. 
			SERVERPROPERTY(N'Edition') [edition],		
			@lastHealthCheck [last_health_check],		
			(SELECT [create_date] FROM sys.[server_principals] WHERE [name] = N'NT SERVICE\SQLWriter') [install_date],
			ISNULL(SERVERPROPERTY(N'IsClustered'), 0) [is_clustered],
			SERVERPROPERTY(N'IsFullTextInstalled') [is_fti_installed], 
			ISNULL(SERVERPROPERTY(N'ErrorLogFileName'), N'(azure)') [error_log_location]
		FROM 
			sys.[dm_os_sys_info]
	) 

	INSERT INTO #keyed ([key], [data])
	SELECT 
		N'instance_detail.' + [rotated].[key], 
		[rotated].[value]
	FROM 
		core [a]
		CROSS APPLY (VALUES ((SELECT [a].* FOR XML RAW, TYPE))) [x]([data])
		CROSS APPLY ( 
			SELECT 
				[node].[key_value].value(N'local-name(.)', N'sysname') [key], 
				[node].[key_value].value(N'.', N'sysname') [value]
			FROM 
				[x].[data].nodes(N'//@*') [node]([key_value])
		) [rotated];

	/*---------------------------------------------------------------------------------------------------------------------------------------------------
	-- Compute:
	---------------------------------------------------------------------------------------------------------------------------------------------------*/
	SET @nodeData = NULL; 
	EXEC dbo.[compute_details] @SerializedOutput = @nodeData OUTPUT;
	INSERT INTO [#keyed] ([key], [data])
	VALUES (N'instance.compute.details', @nodeData);

	SELECT @nodeData = (
		SELECT node_id, node_state_desc, memory_node_id, processor_group, online_scheduler_count, active_worker_count, avg_load_balance, resource_monitor_state
		FROM sys.dm_os_nodes WITH (NOLOCK) 
		FOR XML PATH(N'scheduler'), ROOT(N'schedulers')
	);
	INSERT INTO [#keyed] ([key], [data])
	VALUES (N'instance.compute.schedulers', @nodeData);
	
	/*---------------------------------------------------------------------------------------------------------------------------------------------------
	-- Services (non-auto-start, etc.):
	---------------------------------------------------------------------------------------------------------------------------------------------------*/
	SET @nodeData = NULL;
	EXEC dbo.[server_services]
		@serialized_output = @nodeData OUTPUT; 

	SELECT @nodeData = @nodeData.query(N'
	  <non_autostart_services>{
		for $s in /services/service[
			  (   substring(@servicename, 1, 12) = "SQL Server ("
			   or substring(@servicename, 1, 18) = "SQL Server Agent (" )
			  and not(@startup_type = "Automatic")
			]
		return <service>{ $s/@servicename, $s/@startup_type }</service>
	  }</non_autostart_services>');

	INSERT INTO [#keyed] ([key], [data])
	VALUES(N'security.services.escalated_accounts', ISNULL(@nodeData, N'<non_autostart_services />'));

	/*---------------------------------------------------------------------------------------------------------------------------------------------------
	-- Trace Flags: 
	--	TODO: move this into a sproc... 
	---------------------------------------------------------------------------------------------------------------------------------------------------*/
	-- NOTE: I'm replacing &#x00; or \x00 (null chars) that are ... somehow part of the value being returned from registry keys (i.e., trailing each -T####). 
	INSERT INTO [#keyed] ([key], [data])
	SELECT N'instance.trace_flags.startup_parameters' [key], ISNULL(REPLACE(STUFF((
		SELECT N', ' + CAST([value_data] AS sysname) FROM sys.[dm_server_registry] WHERE [registry_key] LIKE N'%\Parameters' AND [value_name] NOT IN (N'SQLArg0', N'SQLArg1', N'SQLArg2')
		FOR XML PATH(N'')
	), 1, 2, N''), N'&#x00;', N''), N'') [data];
	
	-- enabled TFs: 
	DECLARE @traceStatus table ([TraceFlag] int NOT NULL, [Status] bit NOT NULL, [Global] bit NOT NULL, [Session] bit NOT NULL)
	INSERT INTO @traceStatus ([TraceFlag], [Status], [Global], [Session])
	EXEC ('DBCC TRACESTATUS(-1) WITH NO_INFOMSGS;');

	INSERT INTO [#keyed] ([key], [data])
	SELECT N'instance.trace_flags.enabled' [key], ISNULL(STUFF ((
		SELECT N', ' + CAST([TraceFlag] AS sysname) FROM @traceStatus WHERE [Global] = 1
		FOR XML PATH(N'')
	), 1, 2, N''), N'') [data];



	/*---------------------------------------------------------------------------------------------------------------------------------------------------
	-- Network Details:
	---------------------------------------------------------------------------------------------------------------------------------------------------*/
	SET @nodeData = NULL;
	EXEC dbo.[server_network_details]
		@serialized_output = @nodeData OUTPUT;

	INSERT INTO [#keyed] ([key], [data])
	VALUES(N'instance.network.details', ISNULL(@nodeData, N'<network_details />'));  -- TODO: empty here would be ... a major issue. 


	-- also. Need to add checks for, ideally, firewall ports (via PowerShell?)

	-- HVCI: https://www.notion.so/overachiever/SQL-Server-Performance-Tuning-e0389db9f53a4fd3aa66cc2a1c71043c?source=copy_link#898a8a37cce1496593107ab84d55da37

	/*---------------------------------------------------------------------------------------------------------------------------------------------------
	-- XE Sessions:
	---------------------------------------------------------------------------------------------------------------------------------------------------*/
	SET @nodeData = NULL;
	EXEC [dbo].[list_xe_sessions] @IncludeDiagnostics = 0, @SerializedOutput = @nodeData OUTPUT; 
	INSERT INTO [#keyed] ([key], [data])
	VALUES(N'instance.xe_sessions', ISNULL(@nodeData, N'<sessions />'));

	-- same with ... Data Collector Sets? 
	--		specifically: running, auto-start?, and SIZE of data-files? (this could be pretty dope).

	/*---------------------------------------------------------------------------------------------------------------------------------------------------
	--	PROJECTION:
	---------------------------------------------------------------------------------------------------------------------------------------------------*/
	DECLARE @serialized xml; 
	SELECT @serialized = (
		SELECT 
			[key] [@name], 
			[data] [*]  -- collapsing the CONTENTS of each [data] node 'up/into' place of <data> so that ... we don't have/need stray <data> nodes per each entry. 
		FROM 
			[#keyed]
		FOR XML PATH(N'surface'), ROOT(N'surfaces'), TYPE
	);

	INSERT INTO [#keyed] ([key], [data])
	VALUES(N'output.serialized', @serialized);

	SELECT 
		[key],
		[data] 
	FROM 
		[#keyed]
	ORDER BY 
		[row_id];

	/*---------------------------------------------------------------------------------------------------------------------------------------------------
	-- Storage / Automation:
	---------------------------------------------------------------------------------------------------------------------------------------------------*/
	INSERT INTO dbo.[health_data] ([check_type], [snapshot])
	VALUES (N'server_details', @serialized);

	DECLARE @xmlOutput xml;
	EXEC [admindb]..[default_mail_profile]
		@serialized_output = @xmlOutput OUTPUT; 

	DECLARE @defaultMailProfile sysname = @xmlOutput.value(N'(/default/default_mail_profile)[1]', N'sysname');

	-- TODO: might make sense to offload this to a scalar UDF - just to avoid DRY violations... i.e., standardize this process + formatting/etc (of the body) via a UDF. 
	DECLARE @payload varbinary(MAX) = COMPRESS(CONVERT(varbinary(MAX), @serialized));

	DECLARE @body nvarchar(MAX) = N'=================================================================================================<br/>'
		+ dbo.[format_hex_html](@payload, N'DECLARE @payload varbinary(MAX) = ', 90, 0)
		+ N'=================================================================================================';

	DECLARE @indicators xml = N'<indicators>
	<indicator priority="1">
		<name>Server</name>
		<value>' + @@SERVERNAME + N'</value>
		<style>info</style>
	</indicator>
	<indicator priority="2">
		<name>Collected</name>
		<value>' + CONVERT(sysname, GETDATE(), 8) + N'</value>
		<style>info</style>
		<context>Local Server Time</context>
	</indicator>
	<indicator priority="3">
		<name>Duration</name>
		<value>' + CAST(DATEDIFF(SECOND, @healthCheckStart, GETDATE()) AS sysname) + N'</value>
		<style>info</style>
		<context>Processing Seconds</context>
	</indicator>	
</indicators>'
	
	DECLARE @output nvarchar(MAX);
	EXEC dbo.[format_html_email]
		@classification = N'REPORT',
		@title = N'Server Details',
		@execution_date = @healthCheckStart,
		@recipients = N'mike@overachiever.net',
		@indicators = @indicators,
		@raw_header = N'PAYLOAD',
		@raw = @body,
		@output = @output OUTPUT;

	EXECUTE [msdb].[dbo].[sp_send_dbmail]
		@profile_name = @defaultMailProfile, 
		@recipients  = 'mike@overachiever.net',
		@body        = @output,
		@body_format = 'HTML',
		@subject     = N'Server Details Snapshot';

	RETURN 0;
GO
