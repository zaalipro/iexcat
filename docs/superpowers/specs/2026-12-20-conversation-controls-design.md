# Conversation controls

Keep the existing Onest typography, halftone orb and palette (ink #0F0E0D, surface #171615, text #EDE9E4, muted #8E8983, ember #EC4E14). Keep the project rail and notes pane independently collapsible on desktop; leave phone sheets independent. Place toggles on the conversation header so neither can be hidden by itself.

    Projects | Toggle   Session   Toggle | Notes
             |           Orb             |
             |     Mic  Play  Devices    |
             |     Type a message…  ↑    |

Use a small device panel instead of always showing two long device names. Choose mic and speaker independently, with system output guidance when routing is unavailable. Store choices, pane state and configurable keyboard shortcuts in the server's existing settings row. Share shortcuts and pane state across signed-in sessions; scope hardware choices to a signed, non-authenticating browser ID so that a phone never tries to route to a laptop-only device. Reuse the password login and encrypted API keys. Block sign-in per IP for 15 minutes after five consecutive failures; success clears the count. Defaults: Space held for a single turn, Alt+V (Option+V on Mac) to toggle continuous voice. Ignore editing and repeated keypresses; speech must stop on release even when focus moves.

Use the same channel and session history for typed and spoken messages rather than maintaining two conversations. Idle chat needs only the Brain; an active voice conversation speaks responses. Follow the reference composer: Enter sends, Shift+Enter inserts a newline, IME composition never submits. Do not start audio from ordinary typing. No provider changes or new dependencies.
