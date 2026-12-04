# widgets/message/typing/ — Typing Indicator

## Files
| File | Purpose |
|------|---------|
| `typing_indicator.dart` | Animated three-dot typing bubble shown when a participant is composing; driven by socket events |
| `typing_clipper.dart` | `CustomClipper` that shapes the typing bubble's rounded tail |

## Lifecycle
`TypingIndicator` appears at the bottom of the message list when `ConversationViewController.showTypingIndicator` is true.
`ActionHandler` sets it through `ConversationViewController.setTypingIndicator` on each `typing-indicator` socket event. A show auto-hides after 60 s (a lost stop event), and a new incoming message in the chat hides it.
`setTypingIndicator` also mirrors the flag onto `ChatState.isTyping` (via `ChatsSvc.setTyping`), which the chat-list and pinned tiles read so they never create a controller per row. The main controller (tag == chat guid) clears it on close.

## Animation
Uses a staggered `AnimationController` to bounce each of the three dots at offset intervals. Auto-disposes when hidden.

## Related
- `ConversationViewController.showTypingIndicator`: `lib/services/ui/chat/conversation_view_controller.dart`
- Socket events: `lib/services/network/socket_service.dart`
