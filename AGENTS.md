# Architecture rules

- Keep the resolver as a standalone Python/Docker service; the Garry's Mod addon connects over HTTP, not a Lovable server function.
- Use manually exported Netscape cookies and per-operation temporary cookie jars; yt-dlp must never mutate the uploaded source or a shared jar.
- Accept both addon authentication header spellings and GET/POST resolution requests; the repository contains clients using each protocol.
- Authenticate cookie diagnostics and replacement, and return only classified errors; credential values and raw downloader output must never reach logs or responses.
- Validate this non-web repository with Python compilation and tests; any preview output must be generated from an explicit public file allowlist.