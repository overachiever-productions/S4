/*
	
	-- EXAMPLE: 

				DECLARE @serialized_output xml;
				EXEC [dbo].[escalated_server_permissions]
					@serialized_output = @serialized_output OUTPUT

				SELECT @serialized_output;

	-- TODO: I ... probably need to aggregate explicitly granted PERMS via string_agg()... 

*/

USE [admindb];
GO

IF OBJECT_ID('dbo.[escalated_server_permissions]','P') IS NOT NULL
	DROP PROC dbo.[escalated_server_permissions];
GO

CREATE PROC dbo.[escalated_server_permissions]
	@exclude_deny_state				bit			= 0,				-- these are documented/included in output by DEFAULT.
	@serialized_output				xml			= N'<default/>'	    OUTPUT	
AS
    SET NOCOUNT ON; 

	-- {{##COPYRIGHT}}
	
	DECLARE @targetPermissions table (
		[row_id] int IDENTITY(1,1) NOT NULL,
		[permission] sysname NOT NULL, 
		[allowed_principals] sysname NULL
	);

	INSERT INTO @targetPermissions ([permission], [allowed_principals])
	VALUES
		(N'ALTER ANY CREDENTIAL', N''), 
		(N'ALTER ANY DATABASE', N''), 
		(N'ALTER ANY ENDPOINT', N''), 
		(N'ALTER ANY LINKED SERVER', N''), 
		(N'ALTER ANY LOGIN', N''), 
		(N'ALTER TRACE', N''), 
		(N'AUTHENTICATE SERVER', N'##MS_SQLAuthenticatorCertificate##,##MS_SQLReplicationSigningCertificate##'), 
		(N'CONTROL SERVER', N'##MS_PolicySigningCertificate##'), 
		(N'CREATE ENDPOINT', N''), 
		(N'EXTERNAL ACCESS ASSEMBLY', N''), 
		(N'SHUTDOWN', N''), 
		(N'UNSAFE ASSEMBLY', N'');

	SELECT 
		[p].[name] [principal], 
		[p].[type_desc] [type], 
		[p].[is_disabled], 
		[perms].[state_desc] [permissions_state], 
		[perms].[permission_name]
	INTO 
		#escalatedPerms
	FROM 
		sys.[server_permissions] [perms]
		INNER JOIN sys.[server_principals] [p] ON [perms].[grantee_principal_id] = [p].[principal_id]
		-- MKC: Kinda losing my mind here. Why the F is my @tempTable using Latin1_General_CI_AS_KS_WS? ... like ... the universe no longer makes sense. 
		LEFT OUTER JOIN @targetPermissions [x] ON [perms].[permission_name] = [x].[permission] COLLATE SQL_Latin1_General_CP1_CI_AS
			AND [p].[name] NOT IN (SELECT [result] FROM dbo.split_string([x].[allowed_principals], N',', 1))
	WHERE 
		x.[permission] IS NOT NULL;

	IF @exclude_deny_state = 1 BEGIN
		DELETE FROM [#escalatedPerms] WHERE UPPER([permissions_state]) = N'DENY';
	END;
	
	IF (SELECT dbo.is_xml_empty(@serialized_output)) = 1 BEGIN
		SELECT @serialized_output = ( 
			SELECT 
				[principal] [@name],
				[type] [@type],
				[is_disabled] [@is_disabled],
				[permissions_state] [@permissions_state],
				[permission_name] [@permission_name]
			FROM 
				[#escalatedPerms]
			ORDER BY 
				[principal]
			FOR XML PATH(N'principal'), ROOT(N'principals'), TYPE
		);		
		
		RETURN 0;	
	END;

	SELECT 
		[principal],
		[type],
		[is_disabled],
		[permissions_state],
		[permission_name] 
	FROM 
		[#escalatedPerms]
	ORDER BY 
		[principal];

	RETURN 0;
GO
