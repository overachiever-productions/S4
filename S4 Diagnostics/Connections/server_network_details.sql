/*
	NOT the same as a simple 'dump' of sys.dm_exec_connections ... 
	Instead, this is a high-level snapshot/overview of different networking details. 


	.EXAMPLE: 
	```sql
		
	EXEC [admindb]..server_network_details;

	```

*/

USE [admindb];
GO

IF OBJECT_ID(N'dbo.[server_network_details]', N'P') IS NOT NULL
	DROP PROC dbo.[server_network_details];
GO

CREATE PROC dbo.[server_network_details]
	@serialized_output						xml				= N'<default/>'	    OUTPUT
AS
    SET NOCOUNT ON; 

	-- {{##COPYRIGHT}}
	
	SELECT
		[c].[net_transport],
		[c].[local_net_address],
		[c].[local_tcp_port],
		[s].[program_name]
	INTO 
		#core
	FROM
		[sys].[dm_exec_connections] [c]
		LEFT OUTER JOIN [sys].[dm_exec_sessions] [s] ON [c].[session_id] = [s].[session_id];

	/* Don't care about the SQL Agent as a smell/oddity - it ALWAYS uses Shared memory */
	DELETE FROM 
		#core
	WHERE 
		[net_transport] = N'Shared memory'
		AND [program_name] LIKE N'SQLAgent%';

	DECLARE @transportConnections nvarchar(MAX) = '';

	WITH transports AS ( 
		SELECT
			[net_transport],
			COUNT(*) AS [connection_count]
		FROM
			[#core]
		GROUP BY
			[net_transport]
	) 

	SELECT 
		@transportConnections = STRING_AGG([net_transport] + N':' + CAST([connection_count] AS sysname), N',')
	FROM 
		transports;

	DECLARE @serverName sysname;
	DECLARE @tcpPorts sysname;
	DECLARE @localIPsCount int;
	DECLARE @marsDetected bit;

	WITH [ports] AS ( 
		SELECT DISTINCT [local_tcp_port] FROM [#core]
	) 

	SELECT 
		@serverName = @@SERVERNAME, 
		@tcpPorts = (SELECT STRING_AGG(CONVERT(VARCHAR(10), [local_tcp_port]), ', ') FROM [ports]),
		@tcpPorts = (SELECT TOP 1 [local_tcp_port] FROM [#core] WHERE [local_tcp_port] IS NOT NULL),
		@localIPsCount = COUNT(DISTINCT [local_net_address]), 
		@marsDetected = CASE WHEN @transportConnections LIKE N'%Session%' THEN 1 ELSE 0 END	
	FROM 
		[#core]
	WHERE 
		net_transport  <> N'Shared Memory';

	DECLARE @dacEnabled bit = 0; 
	DECLARE @hadrEnabled bit = 0;
	DECLARE @hadrPort int = NULL;

	IF EXISTS (SELECT NULL FROM sys.endpoints WHERE [name] = N'Dedicated Admin Connection' AND [state_desc] = N'STARTED') BEGIN
		SET @dacEnabled = 1;
	END;

	IF EXISTS (SELECT NULL FROM sys.[tcp_endpoints] WHERE [type_desc] = N'DATABASE_MIRRORING' AND [state_desc] = N'STARTED') BEGIN 
		SET @hadrEnabled = 1;
		SELECT TOP 1 @hadrPort = [port] FROM sys.[tcp_endpoints] WHERE [type_desc] = N'DATABASE_MIRRORING' AND [state_desc] = N'STARTED' ORDER BY [endpoint_id];
	END;

	IF (SELECT dbo.is_xml_empty(@serialized_output)) = 1 BEGIN
		
		SELECT @serialized_output = (
			SELECT 
				@serverName [@server_name],
				@tcpPorts [@tcp_ports],
				@localIPsCount [@server_ips_count],
				@marsDetected [@mars_detected],
				@dacEnabled [@dac_enabled],
				@hadrEnabled [@hadr_enabled],
				@hadrPort [@hadr_port], 
				@transportConnections [*]
			FOR XML PATH(N'network_details'), TYPE
		);

		RETURN 0;
	END;

	SELECT 
		@serverName [server_name],
		@tcpPorts [tcp_ports],
		@localIPsCount [server_ips_count],
		@marsDetected [mars_detected],
		@transportConnections [transport_connections], 
		@dacEnabled [dac_enabled],
		@hadrEnabled [hadr_enabled],
		@hadrPort [hadr_port];

	RETURN 0;
GO
