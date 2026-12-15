/*


	.WARNING: 
		guest access into ANY (user) database = bad-idea(TM). 
		hence, the purpose of this diagnostic. 

	.EXAMPLE: Basic usage/execution: 

	```sql
	USE [SomeNonCriticalDatabase];
	GO 

	GRANT CONNECT TO [guest];
	GO 

	EXEC [admindb]..[guest_accessible_databases]
		@databases = N'{ALL}',
		@non_defaults_only = 1,
		@has_access_only = 1;		
	```

	.EXAMPLE - Serialize Details for Consumption by another Sproc/routine:

	```sql 

	DECLARE @serialized_output xml;
	EXEC [admindb]..[guest_accessible_databases]
		@databases = N'{ALL}',
		@non_defaults_only = 1,
		@has_access_only = 1,
		@serialized_output = @serialized_output OUTPUT;

	SELECT @serialized_output;

	```

*/

USE [admindb];
GO

IF OBJECT_ID(N'dbo.[guest_accessible_databases]', N'P') IS NOT NULL
	DROP PROC dbo.[guest_accessible_databases];
GO

CREATE PROC dbo.[guest_accessible_databases]
	@databases							nvarchar(MAX)				= N'{ALL}', 
	@non_defaults_only					bit							= 0,
	@has_access_only					bit							= 0,
	@serialized_output					xml							= N'<default/>'	    OUTPUT
AS
    SET NOCOUNT ON; 

	-- {{##COPYRIGHT}}
	
	SET @databases = ISNULL(NULLIF(@databases, N''), N'{ALL}');
	SET @non_defaults_only = ISNULL(@non_defaults_only, 0);
	SET @has_access_only = ISNULL(@has_access_only, 0);

	CREATE TABLE #guestAccess (
		[row_id] int IDENTITY(1,1) NOT NULL,
		[database] sysname NOT NULL,  
		[default] bit NULL, 
		[has_access] bit NOT NULL
	);

	DECLARE @errors xml;
	-- TODO: there's a STUPID bug with execute_per_database: https://overachieverllc.atlassian.net/jira/browse/S4-1026 
	EXEC [admindb]..[execute_per_database]
		@Databases = @databases,
		@Statement = N'USE [{CURRENT_DB}]; INSERT INTO #guestAccess ([database], [has_access]) SELECT DB_NAME(), hasdbaccess FROM sys.sysusers WHERE name = ''guest'';',
		@Errors = @errors OUTPUT;

	IF @errors IS NOT NULL BEGIN
		DECLARE @errorString nvarchar(MAX) = CAST(@errors AS nvarchar(MAX));
		RAISERROR(N'Error occurred while checking guest access: %s', 16, 1, @errorString);
		RETURN -1;
	END;

	DECLARE @defaults table (
		[database] sysname NOT NULL, 
		[default] bit NOT NULL
	);

	INSERT INTO @defaults ([database], [default])
	VALUES
		(N'master', 1),
		(N'tempdb', 1),
		(N'msdb', 1);

	UPDATE [ga]
	SET 
		[ga].[default] = ISNULL([d].[default], 0)
	FROM 
		[#guestAccess] [ga]
		LEFT OUTER JOIN @defaults [d] ON [ga].[database] = [d].[database];

	IF @non_defaults_only = 1 BEGIN
		DELETE FROM #guestAccess WHERE [default] = [has_access];
	END;

	IF @has_access_only = 1 BEGIN
		DELETE FROM #guestAccess WHERE [has_access] = 0;
	END;

	IF (SELECT dbo.is_xml_empty(@serialized_output)) = 1 BEGIN
		SELECT @serialized_output = (
			SELECT 
				[default] [@default], 
				[has_access] [@has_access],
				[database] [@database_name]
			FROM 
				[#guestAccess]
			ORDER BY 
				[row_id]
			FOR XML PATH(N'database'), ROOT(N'guest_access_enabled'), TYPE
		);

		RETURN 0;
	END;

	SELECT
		[database],
		[default],
		[has_access]
	FROM
		[#guestAccess]
	ORDER BY
		[row_id];

	RETURN 0;
GO
