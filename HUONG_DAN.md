# Hằng Studio — Hướng dẫn

App quay màn hình + webcam + micro, chạy 100% offline trên máy (không gửi gì đi đâu).

## Build
```
bash scripts/build.sh
```
Kết quả: `dist/Hằng Studio.app`, `dist/HangStudio.dmg` và bản sao `~/Desktop/HangStudio.dmg`.
Lần đầu nên chạy `bash scripts/setup_signing.sh` một lần để tạo chứng chỉ ký cố định (giúp macOS nhớ quyền sau mỗi lần build).

## Cài
Mở `HangStudio.dmg`, kéo "Hằng Studio" vào thư mục Applications.

## Mở lần đầu nếu macOS chặn
- Chuột phải vào app > **Mở** > Mở; hoặc
- Cài đặt hệ thống > Quyền riêng tư & Bảo mật > kéo xuống bấm **Vẫn mở**.

## Cấp 3 quyền
Quay màn hình, Camera, Micro (app có màn hình hướng dẫn bấm từng bước).
Sau khi bật quyền **Quay màn hình** phải **mở lại app** thì quyền mới có hiệu lực (có nút "Mở lại app").

## Ghim vào Dock
Chuột phải icon app trên Dock > Tuỳ chọn > **Giữ trong Dock**.

## Phím tắt
**⌘⇧R** bắt đầu / dừng quay, dùng được cả khi app không ở phía trước. Biểu tượng trên thanh menu cũng có nút Dừng quay.

## Video và ảnh lưu ở đâu
Video: `~/Desktop/Hang Studio/` (mở nhanh bằng nút "Mở thư mục" trong app hoặc "Mở thư mục video" ở menu bar). Ảnh chụp xem thử nằm trong thư mục con `Anh chup`. Tab Thư viện cho xem lại, hiện trong Finder, xoá vào Thùng rác.

## Chấm tím / cam trên thanh menu
Đó là chỉ báo quyền riêng tư của macOS (đang dùng micro/camera/quay màn hình), không ẩn được. Muốn video không có thanh menu thì bật tuỳ chọn **"Ẩn thanh menu macOS khỏi video"**.
