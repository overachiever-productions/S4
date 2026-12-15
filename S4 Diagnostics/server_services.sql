/*


*/

USE [admindb];
GO

IF OBJECT_ID(N'dbo.[server_services]', N'P') IS NOT NULL
	DROP PROC dbo.[server_services];
GO

CREATE PROC dbo.[server_services]

	@serialized_output						xml				= N'<default/>'	    OUTPUT
AS
    SET NOCOUNT ON; 

	-- {{##COPYRIGHT}}
	
	IF (SELECT dbo.is_xml_empty(@serialized_output)) = 1 BEGIN
		SELECT @serialized_output = (
			SELECT 
				[servicename] [@servicename],
				[startup_type_desc] [@startup_type],
				[status_desc] [@status],
				[service_account] [@service_account],
				[is_clustered] [@is_clustered],
				[instant_file_initialization_enabled] [@ifi_enabled]
			FROM 
				sys.[dm_server_services]			
			FOR XML PATH(N'service'), ROOT(N'services'), TYPE
		);
		RETURN 0;
	END;

	SELECT 
		[servicename],
		[startup_type_desc] [startup_type],
		[status_desc] [status],
		[service_account],
		[is_clustered],
		[instant_file_initialization_enabled] [ifi_enabled]
	FROM 
		sys.[dm_server_services]; 

	RETURN 0;
GO