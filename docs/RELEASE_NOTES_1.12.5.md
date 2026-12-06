# Reserve 1.12.5

If you use Reserve 0.9.1 or earlier, download Reserve.dmg, open it, and drag Reserve into Applications. Choose Replace, then reopen Reserve.

Signing in to Cursor could open a page saying "This sign-in link is incomplete or has expired". Reserve opened the link before Cursor had finished printing it. Reserve now waits for the whole link and opens it once.

On older Cursor CLI versions, Reserve could also say you were signed out when you weren't, because those versions don't understand the status check Reserve used. Reserve now falls back to the older check, so a signed-in account stays connected.

If your Cursor card asks you to sign in after updating, click **Sign in** on that card once.
