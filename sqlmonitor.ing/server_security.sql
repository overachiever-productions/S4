/*


*/

USE [admindb];
GO

IF OBJECT_ID(N'dbo.[server_security]', N'P') IS NOT NULL
	DROP PROC dbo.[server_security];
GO

CREATE PROC dbo.[server_security]
	@event_data							xml				= NULL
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

	INSERT INTO [#keyed] ([key], [data])
	VALUES (
		N'security.detail.server_name',
		@@SERVERNAME
	);

	/*---------------------------------------------------------------------------------------------------------------------------------------------------
	-- Failed Logins:
	---------------------------------------------------------------------------------------------------------------------------------------------------*/
	SET @nodeData = NULL;
	EXEC [admindb]..[login_failures]
		@event_data = @event_data, 
		@serialized_output = @nodeData OUTPUT; 
	
	INSERT INTO [#keyed] ([key], [data])
	VALUES (N'security.logs.failed_logins', ISNULL(@nodeData, N'<failures/>'));

	/*---------------------------------------------------------------------------------------------------------------------------------------------------
	-- (OBVIOUS) Escalated Service Accounts:
	---------------------------------------------------------------------------------------------------------------------------------------------------*/
	SET @nodeData = NULL;
	EXEC [admindb]..[server_services]
		@serialized_output = @nodeData OUTPUT; 

	SELECT @nodeData = @nodeData.query(N'
	  <services_running_escalated>{
		for $s in /services/service[@service_account = "NT AUTHORITY\SYSTEM"]
		return <service>{ $s/@servicename, $s/@service_account }</service>
	  }</services_running_escalated>');

	INSERT INTO [#keyed] ([key], [data])
	VALUES(N'security.services.escalated_service_accounts', ISNULL(@nodeData, N'<services_running_escalated />'));

	/*---------------------------------------------------------------------------------------------------------------------------------------------------
	-- Failed Logins NOT audited:
	---------------------------------------------------------------------------------------------------------------------------------------------------*/
	DECLARE @level int;
	EXEC master.dbo.xp_instance_regread N'HKEY_LOCAL_MACHINE', N'Software\Microsoft\MSSQLServer\MSSQLServer', N'AuditLevel', @level OUTPUT;

	IF @level IS NULL OR @level < 2 BEGIN
		INSERT INTO [#keyed] ([key], [data])
		VALUES(N'security.logs.failed_logins_not_audited', N'<current_audit_level>' + CAST(ISNULL(@level, -1) AS sysname) + N'</current_audit_level>');
	END;

	/*---------------------------------------------------------------------------------------------------------------------------------------------------
	-- NTLM Detected:
	---------------------------------------------------------------------------------------------------------------------------------------------------*/
	-- NTLM (Retirement) Detection:
	IF EXISTS (SELECT NULL FROM sys.[dm_exec_connections] WHERE [auth_scheme] = N'NTLM') BEGIN
		INSERT INTO [#keyed] ([key], [data])
		VALUES(N'security.endpoints.ntlm_auth_detected', '<true />');
	END;

	/*---------------------------------------------------------------------------------------------------------------------------------------------------
	-- Escalated Permissions
	---------------------------------------------------------------------------------------------------------------------------------------------------*/
	SET @nodeData = NULL; 
	EXEC [dbo].[escalated_server_permissions] @serialized_output = @nodeData OUTPUT; 

	INSERT INTO [#keyed] ([key], [data])
	VALUES(N'security.databases.escalated_permissions', ISNULL(@nodeData, N'<principals />'));

	/*---------------------------------------------------------------------------------------------------------------------------------------------------
	-- Escalated Principals and/or Principals with Escalated Permissions currently running as LIKELY apps: 
	---------------------------------------------------------------------------------------------------------------------------------------------------*/
	CREATE TABLE #escalatedPrincipals (
		[row_id] int IDENTITY(1,1) NOT NULL,
		[principal] sysname NOT NULL, 
		[escalation_type] sysname NOT NULL, 
		[escalation_detail] sysname NOT NULL
	);
	
	IF (SELECT dbo.is_xml_empty(@nodeData)) = 1 BEGIN
		INSERT INTO #escalatedPrincipals ([principal], [escalation_type], [escalation_detail])
		SELECT
			 [m].[n].value(N'@principal', N'sysname') [principal],
			 N'SERVER ROLE MEMBER' [escalation_type],
			 [r].[n].value(N'@name', N'sysname') [role]
		FROM
			@nodeData.nodes(N'/roles/role') [r]([n])
			CROSS APPLY [r].[n].nodes(N'member') [m]([n]);
	END;

	SET @nodeData = NULL; 
	EXEC [dbo].[escalated_server_permissions] @exclude_deny_state = 1, @serialized_output = @nodeData OUTPUT; 

	IF (SELECT dbo.is_xml_empty(@nodeData)) = 1 BEGIN
		WITH core AS (
			SELECT 
				[p].[p].value(N'@name', N'sysname') [name],
				[p].[p].value(N'@is_disabled', N'bit') [is_disabled],
				[p].[p].value(N'@permissions_state', N'sysname') [permissions_state],
				[p].[p].value(N'@permission_name', N'sysname') [permission_name]
			FROM 
				@nodeData.nodes(N'/principals/principal') [p]([p])
		) 

		INSERT INTO [#escalatedPrincipals] ([principal], [escalation_type], [escalation_detail])
		SELECT 
			[name] [principal],
			N'EXPLICIT PERMISSION' [escalation_type],
			[permission_name] [escalation_detail]
		FROM 
			[core]
		WHERE 
			[is_disabled] = 0;		
	END;

	SET @nodeData = NULL;
	IF EXISTS (SELECT NULL FROM [#escalatedPrincipals]) BEGIN
		SELECT @nodeData = (
			SELECT
				[host_name] [@host_name],
				[login_name] [@principal],
				[program_name] [@application],
				DB_NAME([database_id]) [@database]
			FROM
				[sys].[dm_exec_sessions]
			WHERE
				[host_name] IS NOT NULL 
				AND [login_name] IN (SELECT DISTINCT [principal] FROM [#escalatedPrincipals]) 
				AND [program_name] NOT LIKE N'%Management Studi%'
			FOR XML PATH(N'application'), ROOT(N'applications'), TYPE
		);
	END;
	
	INSERT INTO [#keyed] ([key], [data])
	VALUES(N'security.principals.possibly_escalated_apps', ISNULL(@nodeData, N'<applications />'));

/*---------------------------------------------------------------------------------------------------------------------------------------------------
-- Other security details to check:
---------------------------------------------------------------------------------------------------------------------------------------------------*/
	-- Two very important tasks to address: a) get the SQL Server Service Account (and SQL Server Agent). IS this account (and/or the SQL Agent) a member of local admins or any other 'elevated' group. 
	--		this is interesting - for DOMAIN memberships: https://stackoverflow.com/a/23627710/11191
	--		otherwise, Get-LocalGroupMember ... works - and I guess I could just WHERE the outputs of Get-LocalGroupMember and report on whether <sqlservice_account> -in $... etc. 
	--			and, probably want to check for Local Administrators and Power Users? 

	-- TLS (required) and other encryption details (I'll have to grab via PowerShell... but, TLS versions enabled/supported - like SSL3.0 or TLS1.0, 1.1 are problems/etc.)

	-- (string)concate members of SysAdmin and ... warning if count of "," > x. 
	-- audit details (if they're running?)
	-- misconfigured accounts - members of sysadmin with ... explicit perms in dbs. or members of db_owner with explicit db_reader/writer etc? 
	-- who can interact with jobs (i.e., similar to sysadmins, but jobs-level interactions - as this is a security ... touch-point/concern). 
			-- should be able to implement this FAIRLY similarly to ... dbo.escalated_permissions? i.e., guessing there are some either ROLEs or permissions assignable within msdb that I can enumerate, etc. 
	-- linked servers with potential issues. 
		-- any STUPID permissions / mappings? 
		--		nice resource: https://vladdba.com/2023/07/10/securing-sql-server-linked-servers/
	-- anything else from my audits / security folders and scripts? 

-- HVCI ...									[not implemented and ... partially a perf ... concern/issue/smell-ish as well]
--														in terms of HVCI ... if it's NOT needed ... then it's a full-on perf issue. big time. 												
--	TLS / SSL versions enabled					[not implemented]

	/*---------------------------------------------------------------------------------------------------------------------------------------------------
	-- Unsafe CLR:
	---------------------------------------------------------------------------------------------------------------------------------------------------*/
	SET @nodeData = NULL; 
	EXEC [dbo].[nonsafe_clr_assemblies]	@serialized_output = @nodeData OUTPUT;
	INSERT INTO [#keyed] ([key], [data])
	VALUES(N'security.databases.non-safe_clr_assemblies', ISNULL(@nodeData, N'<assemblies />'));

	/*---------------------------------------------------------------------------------------------------------------------------------------------------
	-- Other Stuff:
	---------------------------------------------------------------------------------------------------------------------------------------------------*/
	-- sp_OA sprocs/code and/or OLEDB ... code: "D:\Dropbox\Projects\SQLServerAudits.com\Scripts\Diagnostics\List all OLE DB Procs Accross ALL databases.sql"
	
	-- startup triggers? 
	-- any non-standard endpoints? 


	-- logon triggers? 

	-- orphaned users and/or ... rogues? 

	/*---------------------------------------------------------------------------------------------------------------------------------------------------
	-- Databases that allow guest access: 
	---------------------------------------------------------------------------------------------------------------------------------------------------*/
	SET @nodeData = NULL;
	EXEC [admindb]..[guest_accessible_databases]
		@databases = N'{ALL}',
		@non_defaults_only = 1,
		@has_access_only = 1,
		@serialized_output = @nodeData OUTPUT;

	INSERT INTO [#keyed] ([key], [data])
	VALUES(N'security.databases.guest_access_enabled', ISNULL(@nodeData, N'<databases />'));

	/*---------------------------------------------------------------------------------------------------------------------------------------------------
	-- Other Checks:
	---------------------------------------------------------------------------------------------------------------------------------------------------*/
	-- Ring-buffer security checks: https://www.notion.so/overachiever/View-RING_BUFFER_SECURITY_ERRORs-195bbdd3bf7f462581b9f9a4d506afed?v=91bdb4a8444243d08a85cd9d35bcd58d&source=copy_link

	-- MAYBE (would need some serious weaponization/improvements, but not a terrible idea): "D:\Dropbox\Projects\SQLServerAudits.com\Scripts\Diagnostics\Security\Find SQL Injection and Other Vulnerabilities.sql"

	-- ALSO:
	-- https://github.com/NetSPI/PowerUpSQL/tree/master/presentations
	-- i've got SOME notes on this stuff still in OneNote: https://onedrive.live.com/view.aspx?resid=317871804FB2B12D!2557&migratedtospo=true&wd=target%28Audits.one%7C4fc78cfc-fda6-4fe1-9a8a-57d25274ec07%2FPwning%20SQL%20Server%20Presentation%7C6ff3ca05-2f25-4cfa-8d36-3a8964202ef5%2F%29&wdorigin=NavigationUrl
	--	along with a 'link note' in ... Notion: https://www.notion.so/overachiever/SQL-Server-Security-Attack-Surfaces-bea68f06e93e4f93b397fe70ed3a8ddc?v=7ff00182e1694886a1ab9a243c58e078

	/*---------------------------------------------------------------------------------------------------------------------------------------------------
	-- (INITIAL) Check for Presence of SSMS / Copilot AGENTs/CONSTITUTION instructions: 
	---------------------------------------------------------------------------------------------------------------------------------------------------*/
	-- TODO: eventually, this'll become it's own diagnostic: 
	CREATE TABLE #instructions (
		[row_id] int IDENTITY(1,1) NOT NULL,
		[database] sysname NOT NULL,
		[document_name] sysname NOT NULL
	);

	DECLARE @sql nvarchar(MAX) = N'USE [{CURRENT_DB}];
	INSERT INTO [#instructions] ([database], [document_name])
	SELECT
		N''{CURRENT_DB}'' [database],
		[e].[name] [document_name]
	FROM
		[sys].[extended_properties] [e]
	WHERE
		[e].[name] LIKE N''%.MD'' COLLATE SQL_Latin1_General_CP1_CI_AS; ';

	DECLARE @errors xml;
	EXEC admindb..[execute_per_database]
		@Databases = N'{ALL}',
		@Statement = @sql,
		@Errors = @errors OUTPUT; 

	IF @errors IS NOT NULL BEGIN
		INSERT INTO [#keyed] ([key], [data])
		VALUES(N'security.ai_instructions.errors', @errors);
	END; 

	IF EXISTS (SELECT NULL FROM [#instructions]) BEGIN
		SELECT @nodeData = (
			SELECT 
				[database] [@name], 
				[document_name] [*]
			FROM 
				[#instructions]
			FOR XML PATH(N'instruction'), ROOT(N'instructions'), TYPE
		);
		INSERT INTO [#keyed] ([key], [data])
		VALUES(N'security.ai_instructions', ISNULL(@nodeData, N'<databases />'));
	END;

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
	VALUES (N'server_security', @serialized);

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
		@title = N'Server Security',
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
		@subject     = N'Server Security Snapshot';

	RETURN 0;
GO
