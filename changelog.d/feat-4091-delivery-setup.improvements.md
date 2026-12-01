- "Public CDN URL" is now "Public URL": the address the live site is linked by. Left empty, the link next to a deployed build uses the live environment's domain, for every strategy: over `https` for rsync and S3, with the admin's scheme and port for a site this installation serves.

- A host key scan that gets no answer says the host did not answer in time or refused the scan, instead of that it answered with no keys, and a dry run the host refuses with `Permission denied (publickey…)` says to check `authorized_keys` and, on cPanel, to Authorize the key.
