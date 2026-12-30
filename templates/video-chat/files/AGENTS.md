# {{appName}} — Video Chat

Built with the HAL-C2 **Video Chat** template (`{{templateId}}` v{{templateVersion}}).

## Stack & Options

- **Signaling & Rooms**: Elixir/OTP (supervised room GenServers + WebSockets) + Ash Framework (`{{appSnake}}`, module `{{appModule}}`)
- **Media & UI**: Ljós UI + `ljos_webrtc` & `ljos_webrtc_module` (`https://github.com/hal-c2/ljos-ui`) + `Ljos.Components`
- **In-call chat**: `{{option.include-chat}}`
- **Recording controls**: `{{option.include-recording}}`

## Core Architecture

- Keep WebRTC signaling (SDP offer/answer, trickle ICE candidates, peer join/leave, mute state) cleanly separated inside supervised Elixir room processes with strict room-token authorization.
- Use `ljos_webrtc` / `ljos_webrtc_module` for camera/mic capture, peer connections, remote video surfaces, and device switching inside Ljós UI.
- Always display clear local mic/camera active states and handle peer disconnects and ICE restarts gracefully.
- Keep `mise run check` passing on every slice.
