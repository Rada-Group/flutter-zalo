## Unreleased

* fix(login): port zca-js 1a718e1 (QR login) và 7d514b9 (session bootstrap).
  QR: continue=chat.zalo.me, generate `cliGenQR=0`, bỏ verify-client, quét lần 2
  (status 4) phát lại event `qrGenerated` với QR mới, status 5 thất bại, HTTP
  502/504 khi poll coi như đang chờ, waiting-confirm bỏ gToken/gAction và dùng
  `data.url`. Session: getServerInfo trước login (sp_mtn/bkt = -1) và sau login
  (dr_config + floatMenuPos), signkey trên mọi param; `ZaloDartClient` nhận thêm
  `viewerKey` tuỳ chọn. Additive, không đổi API công khai hiện có.
* chore: `ZaloDartClient.getGroupChatHistory` đánh dấu `@Deprecated` (Zalo đã
  gỡ `/api/group/history`).
* feat(notifications): `ZaloGroupNotificationRepository.disabledIds` trả các
  thread người dùng đã chủ động tắt (dùng cho mặc định BẬT theo nhóm ở pam-driver).
* fix(login): bump `zpw_ver` 671 → 685 cho khớp API version hiện hành của Zalo
  (port zca-js PR #327) — version cũ bị server từ chối gây lỗi session/đăng nhập.
* fix(login): suy `sec-ch-ua` và `sec-ch-ua-platform` trực tiếp từ User-Agent
  thay vì hardcode (port zca-js PR #303) — đảm bảo client hints luôn khớp UA,
  tránh anti-bot Zalo phát hiện fingerprint mismatch và ban session.
* fix(listener): bỏ qua gói tin realtime không giải mã được thay vì để lỗi làm
  sập listener (port zca-js PR #303) — bình thường với một số event reaction/hệ thống.

## 0.0.1

* TODO: Describe initial release.
