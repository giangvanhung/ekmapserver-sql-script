-- Run in a dedicated DBA-owned database on the SQL Server instance.
-- Only operations may modify configuration. Use an existing writable volume on A.
CREATE TABLE dbo.BackupTarget
(
    DatabaseId int IDENTITY PRIMARY KEY,
    DatabaseName sysname NOT NULL UNIQUE,
    PrimaryDirectory nvarchar(180) NOT NULL,
    SecondaryEnabled bit NOT NULL DEFAULT 0,
    Enabled bit NOT NULL DEFAULT 1
);
CREATE TABLE dbo.BackupRequest
(
    BackupId uniqueidentifier NOT NULL PRIMARY KEY DEFAULT NEWSEQUENTIALID(),
    DatabaseId int NOT NULL REFERENCES dbo.BackupTarget(DatabaseId),
    BackupType varchar(12) NOT NULL CHECK (BackupType IN ('Full', 'Differential', 'Log')),
    RequestedByUserId bigint NULL,
    Note nvarchar(500) NULL,
    RequestedAt datetime2 NOT NULL DEFAULT SYSUTCDATETIME(),
    StartedAt datetime2 NULL,
    FinishedAt datetime2 NULL,
    FilePath nvarchar(260) NULL,
    SizeBytes bigint NULL,
    VerifiedAt datetime2 NULL,
    Status varchar(20) NOT NULL DEFAULT 'Queued'
        CHECK (Status IN ('Queued', 'Running', 'Failed', 'Warning', 'Succeeded')),
    CopyStatus varchar(12) NOT NULL DEFAULT 'Pending'
        CHECK (CopyStatus IN ('Pending', 'Failed', 'Copied', 'Skipped', 'NotConfigured')),
    FailureStage varchar(16) NULL,
    ErrorDetails nvarchar(2048) NULL
);
CREATE UNIQUE INDEX UX_BackupRequest_Active ON dbo.BackupRequest(DatabaseId)
    WHERE Status IN ('Queued', 'Running');
CREATE TABLE dbo.BackupMfaAttempt
(
    UserId bigint NOT NULL PRIMARY KEY,
    WindowStart datetime2 NOT NULL,
    Attempts int NOT NULL
);
GO
CREATE OR ALTER PROCEDURE dbo.usp_RegisterBackupMfaAttempt @UserId bigint
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @start datetime2, @attempts int, @now datetime2 = SYSUTCDATETIME();
    BEGIN TRANSACTION;
    SELECT @start = WindowStart, @attempts = Attempts
    FROM dbo.BackupMfaAttempt WITH (UPDLOCK, HOLDLOCK) WHERE UserId = @UserId;
    IF @start IS NULL
        INSERT dbo.BackupMfaAttempt VALUES (@UserId, @now, 1);
    ELSE IF @start <= DATEADD(minute, -10, @now)
        UPDATE dbo.BackupMfaAttempt SET WindowStart = @now, Attempts = 1 WHERE UserId = @UserId;
    ELSE IF @attempts < 5
        UPDATE dbo.BackupMfaAttempt SET Attempts = Attempts + 1 WHERE UserId = @UserId;
    ELSE
    BEGIN
        COMMIT;
        SELECT CONVERT(bit, 0);
        RETURN;
    END;
    COMMIT;
    SELECT CONVERT(bit, 1);
END;
GO
CREATE OR ALTER PROCEDURE dbo.usp_GetBackupTargets
AS
BEGIN
    SET NOCOUNT ON;
    SELECT DatabaseId, DatabaseName FROM dbo.BackupTarget WHERE Enabled = 1 ORDER BY DatabaseName;
END;
GO
CREATE OR ALTER PROCEDURE dbo.usp_QueueDatabaseBackup
    @DatabaseId int,
    @BackupType varchar(12),
    @RequestedByUserId bigint,
    @Note nvarchar(500) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRANSACTION;

    IF NOT EXISTS (SELECT 1 FROM dbo.BackupTarget WITH (UPDLOCK, HOLDLOCK)
                   WHERE DatabaseId = @DatabaseId AND Enabled = 1)
        THROW 50001, 'Backup target unavailable.', 1;
    IF @BackupType IS NULL OR @BackupType NOT IN ('Full', 'Differential', 'Log')
        THROW 50002, 'Invalid backup type.', 1;
    IF EXISTS (SELECT 1 FROM dbo.BackupRequest WHERE DatabaseId = @DatabaseId
               AND Status IN ('Queued', 'Running'))
        THROW 50003, 'A backup is already queued or running.', 1;
    IF @RequestedByUserId IS NOT NULL AND EXISTS
       (SELECT 1 FROM dbo.BackupRequest WHERE DatabaseId = @DatabaseId
        AND RequestedByUserId IS NOT NULL
        AND RequestedAt > DATEADD(hour, -1, SYSUTCDATETIME()))
        THROW 50004, 'Manual backup is limited to one request per database per hour.', 1;

    DECLARE @created TABLE (BackupId uniqueidentifier NOT NULL);
    INSERT dbo.BackupRequest (DatabaseId, BackupType, RequestedByUserId, Note)
        OUTPUT inserted.BackupId INTO @created
        VALUES (@DatabaseId, @BackupType, @RequestedByUserId, @Note);
    COMMIT;
    SELECT BackupId FROM @created;
END;
GO
CREATE OR ALTER PROCEDURE dbo.usp_CreateDatabaseBackup
    @DatabaseId int,
    @BackupType varchar(12),
    @RequestedByUserId bigint,
    @Note nvarchar(500) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    IF @RequestedByUserId IS NULL OR @RequestedByUserId <= 0
        THROW 50002, 'A valid requesting user is required.', 1;
    EXEC dbo.usp_QueueDatabaseBackup @DatabaseId, @BackupType, @RequestedByUserId, @Note;
END;
GO
CREATE OR ALTER PROCEDURE dbo.usp_GetPendingBackupCopies
AS
BEGIN
    SET NOCOUNT ON;
    SELECT BackupId, FilePath FROM dbo.BackupRequest
    WHERE VerifiedAt IS NOT NULL AND Status = 'Warning' AND CopyStatus IN ('Pending', 'Failed')
    ORDER BY RequestedAt;
END;
GO
CREATE OR ALTER PROCEDURE dbo.usp_RecordBackupCopy
    @BackupId uniqueidentifier,
    @Copied bit
AS
BEGIN
    SET NOCOUNT ON;
    UPDATE dbo.BackupRequest SET CopyStatus = CASE WHEN @Copied = 1 THEN 'Copied' ELSE 'Failed' END,
        Status = CASE WHEN @Copied = 1 THEN 'Succeeded' ELSE 'Warning' END
    WHERE BackupId = @BackupId AND VerifiedAt IS NOT NULL AND Status = 'Warning';
END;
GO
CREATE OR ALTER PROCEDURE dbo.usp_VerifyBackup
    @BackupId uniqueidentifier
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @path nvarchar(260);
    SELECT @path = FilePath FROM dbo.BackupRequest WHERE BackupId = @BackupId AND Status = 'Running';
    IF @path IS NULL THROW 50005, 'No backup file to verify.', 1;
    RESTORE VERIFYONLY FROM DISK = @path WITH CHECKSUM;
    UPDATE dbo.BackupRequest SET VerifiedAt = SYSUTCDATETIME() WHERE BackupId = @BackupId;
END;
GO
CREATE OR ALTER PROCEDURE dbo.usp_ProcessDatabaseBackup
AS
BEGIN
    SET NOCOUNT ON;
    IF @@TRANCOUNT <> 0 THROW 50006, 'Run the worker outside a transaction.', 1;
    DECLARE @lockResult int;
    EXEC @lockResult = sys.sp_getapplock @Resource = 'eKMapDatabaseBackupWorker',
        @LockMode = 'Exclusive', @LockOwner = 'Session', @LockTimeout = 0;
    IF @lockResult < 0 RETURN;

    DECLARE @id uniqueidentifier, @database sysname, @type varchar(12), @directory nvarchar(180),
            @userId bigint, @secondaryEnabled bit, @path nvarchar(260), @stage varchar(16) = 'Backup';
    BEGIN TRY
        UPDATE dbo.BackupRequest SET Status = 'Failed', FailureStage = 'Interrupted',
            CopyStatus = 'Skipped', FinishedAt = SYSUTCDATETIME()
        WHERE Status = 'Running';

        SELECT TOP (1) @id = r.BackupId, @database = t.DatabaseName, @type = r.BackupType,
            @directory = CASE WHEN t.Enabled = 1 THEN t.PrimaryDirectory END,
            @userId = r.RequestedByUserId, @secondaryEnabled = t.SecondaryEnabled
        FROM dbo.BackupRequest r JOIN dbo.BackupTarget t ON t.DatabaseId = r.DatabaseId
        WHERE r.Status = 'Queued' ORDER BY r.RequestedAt, r.BackupId;
        IF @id IS NOT NULL
        BEGIN
            UPDATE dbo.BackupRequest SET Status = 'Running', StartedAt = SYSUTCDATETIME() WHERE BackupId = @id;
            IF @directory IS NULL OR NOT EXISTS (SELECT 1 FROM sys.databases WHERE name = @database AND state = 0)
                THROW 50007, 'Backup database unavailable.', 1;

            SET @path = CONCAT(@directory, N'\', CONVERT(nvarchar(36), @id),
                CASE WHEN @type = 'Log' THEN N'.trn' ELSE N'.bak' END);
            UPDATE dbo.BackupRequest SET FilePath = @path WHERE BackupId = @id;

            IF @type = 'Log'
            BEGIN
                IF @userId IS NULL BACKUP LOG @database TO DISK = @path WITH CHECKSUM;
                ELSE BACKUP LOG @database TO DISK = @path WITH CHECKSUM, COPY_ONLY;
            END
            ELSE IF @type = 'Differential'
                BACKUP DATABASE @database TO DISK = @path WITH DIFFERENTIAL, CHECKSUM;
            ELSE IF @userId IS NOT NULL
                BACKUP DATABASE @database TO DISK = @path WITH COPY_ONLY, CHECKSUM;
            ELSE
                BACKUP DATABASE @database TO DISK = @path WITH CHECKSUM;

            SET @stage = 'Verification';
            EXEC dbo.usp_VerifyBackup @BackupId = @id;
            DECLARE @size bigint;
            SELECT TOP (1) @size = CONVERT(bigint, b.compressed_backup_size)
            FROM msdb.dbo.backupset b JOIN msdb.dbo.backupmediafamily m ON b.media_set_id = m.media_set_id
            WHERE m.physical_device_name = @path ORDER BY b.backup_set_id DESC;
            IF ISNULL(@size, 0) <= 0 THROW 50008, 'Backup size could not be confirmed.', 1;

            UPDATE dbo.BackupRequest SET SizeBytes = @size, Status = 'Warning',
                CopyStatus = CASE WHEN @secondaryEnabled = 1 THEN 'Pending' ELSE 'NotConfigured' END,
                FinishedAt = SYSUTCDATETIME() WHERE BackupId = @id;
        END;
    END TRY
    BEGIN CATCH
        UPDATE dbo.BackupRequest SET Status = 'Failed', CopyStatus = 'Skipped',
            FailureStage = @stage, ErrorDetails = ERROR_MESSAGE(), FinishedAt = SYSUTCDATETIME()
        WHERE BackupId = @id;
        EXEC sys.sp_releaseapplock @Resource = 'eKMapDatabaseBackupWorker', @LockOwner = 'Session';
        THROW;
    END CATCH;
    EXEC sys.sp_releaseapplock @Resource = 'eKMapDatabaseBackupWorker', @LockOwner = 'Session';
END;
GO
CREATE OR ALTER PROCEDURE dbo.usp_GetBackupHistory
    @BackupId uniqueidentifier = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SELECT TOP (100) r.BackupId, t.DatabaseName, r.BackupType, r.RequestedByUserId,
        r.Note, r.RequestedAt, r.StartedAt, r.FinishedAt, r.SizeBytes, r.VerifiedAt,
        r.Status, r.CopyStatus, r.FailureStage
    FROM dbo.BackupRequest r JOIN dbo.BackupTarget t ON t.DatabaseId = r.DatabaseId
    WHERE @BackupId IS NULL OR r.BackupId = @BackupId
    ORDER BY r.RequestedAt DESC, r.BackupId;
END;
GO
CREATE OR ALTER PROCEDURE dbo.usp_GetBackupStatus @BackupId uniqueidentifier
AS
BEGIN
    SET NOCOUNT ON;
    IF @BackupId IS NULL RETURN;
    EXEC dbo.usp_GetBackupHistory @BackupId = @BackupId;
END;
GO
CREATE ROLE backup_web;
GRANT EXECUTE ON dbo.usp_GetBackupTargets TO backup_web;
GRANT EXECUTE ON dbo.usp_GetBackupHistory TO backup_web;
GRANT EXECUTE ON dbo.usp_GetBackupStatus TO backup_web;
GRANT EXECUTE ON dbo.usp_RegisterBackupMfaAttempt TO backup_web;
GRANT EXECUTE ON dbo.usp_CreateDatabaseBackup TO backup_web;
CREATE ROLE backup_copy;
GRANT EXECUTE ON dbo.usp_GetPendingBackupCopies TO backup_copy;
GRANT EXECUTE ON dbo.usp_RecordBackupCopy TO backup_copy;
GO
