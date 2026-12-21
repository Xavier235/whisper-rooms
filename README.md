# Whisper Rooms

Anonymous chat by room code. No account, no real name shown. Messages stay visible in the room for its 24-hour life, so someone who joins later with the code sees earlier messages right away.
One person creates a room and shares the link/code. Each visitor gets a random codename and a private per-room token saved only in their own browser, so returning later on the same browser/phone brings back the same codename. A different browser/device gets a new codename.

Rooms expire after 24 hours (messages/people are removed). Messages are limited to 1000 characters and rate-limited on the server. The database tables are locked: visitors can only use the guarded functions (create/join/history/send/admin check), never read the tables directly with the public key.

Honest wording on the site says the owner/admin can see which codename sent which message, for safety. The owner panel file is intentionally not linked from the public page; its login secret is checked against a bcrypt hash in the database (`crypt` in `admin_overview`), never stored in this repo or the frontend.

Backend: a free Supabase project holds the tables/functions in `schema.sql`.
Frontend: static `index.html` (GitHub Pages).
