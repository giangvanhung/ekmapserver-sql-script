# Cấu hình backup eKMapServer

## Dev với SQL Server trên máy sếp và IIS trên máy dev

1. Trên máy dev, tạo thư mục riêng ngoài IIS, ví dụ `D:\eKMapServerBackups`. Chia sẻ qua SMB với đường dẫn UNC ví dụ `\\DEV-PC\eKMapServerBackups`. Tài khoản dịch vụ SQL Server trên máy sếp cần quyền đọc và ghi tại cả share lẫn NTFS. Tài khoản IIS chỉ cần kết nối SQL qua bước 3. Giới hạn SMB cho máy SQL được phép truy cập.
2. DBA tạo database quản lý backup riêng trên cùng SQL instance với database nghiệp vụ và chạy `DatabaseBackup.sql` trong database quản lý mới. DBA đăng ký tên database nghiệp vụ và UNC trên trong `dbo.BackupTarget`. Giữ `SecondaryEnabled = 0` khi chưa có kho độc lập.
3. DBA tạo SQL login riêng cho IIS, ánh xạ thành database user trong database quản lý và thêm user vào role `backup_web`. Cấu hình `ConnectionStrings__DatabaseBackup` ở IIS, trỏ tới database quản lý trên máy sếp. Giữ thông tin đăng nhập trong cấu hình triển khai của IIS.
4. DBA cấu hình SQL Server Agent chạy `EXEC dbo.usp_ProcessDatabaseBackup;` định kỳ trong database quản lý. Nếu phiên bản SQL Server thiếu Agent, chạy bằng Task Scheduler và `sqlcmd -b` dưới tài khoản vận hành tương ứng. Quyền backup trên database nghiệp vụ, xác minh và đọc lịch sử trong `msdb` thuộc tiến trình vận hành trên máy SQL.
5. Tài khoản Host Admin đã bật ứng dụng xác thực mở **Sao lưu cơ sở dữ liệu**, chọn database và nhập mã xác thực. Sau khi worker chạy, bấm **Làm mới** để xem kết quả xác minh và trạng thái sao chép.

## Lịch và lưu trữ khi triển khai công ty

- Để chạy theo lịch, DBA tạo SQL Server Agent job gọi `dbo.usp_QueueDatabaseBackup` với ID database, loại backup và `@RequestedByUserId = NULL`. Cấu hình lịch và cảnh báo job bằng SQL Server Agent hoặc công cụ vận hành tương đương. Full thủ công dùng `COPY_ONLY`. Dùng Full theo lịch làm mốc cho Differential và định kỳ restore thử chuỗi backup tại môi trường test.
- Khi có kho độc lập, DBA bật `SecondaryEnabled` và lập lịch chạy `Copy-DatabaseBackups.ps1` dưới tài khoản vận hành có role SQL `backup_copy`, quyền đọc file nguồn và quyền tạo file tại kho dự phòng. Chạy trên máy nhìn thấy cùng đường dẫn file như SQL Server. Script kiểm tra SHA-256, giữ file nguồn và thử lại các bản sao lỗi ở lần chạy sau.
- Điều chỉnh SQL instance, thư mục chính và kho dự phòng qua cấu hình triển khai. Giao diện nhận danh sách database đã bật cùng trạng thái, kết quả xác minh và kết quả sao chép.
