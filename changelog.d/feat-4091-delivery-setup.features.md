- The delivery setup has its own screen, Delivery setup (`/admin/config/publishing/setup`), opened from Publishing and from the site's Delivery section under Sites: rsync is five numbered steps (target, SSH key, host key, connection, files on the target), each with its state, and the options are saved apart from the target.

- The rsync or S3 target is chosen from the targets the site may use, or filled in when there is one, instead of typed.

- Publishing says which setup step deploys still wait for, and how many entries a deploy found on the target that Brando did not put there.
