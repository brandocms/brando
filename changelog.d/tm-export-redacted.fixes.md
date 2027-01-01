- An entry whose content type has an attribute named as a password, such as `relay_password`, can be exported and imported. Its value stays out of the bundle.

- A key named as a password in an attribute that is a map, such as `smtp_password` in `settings`, is no longer gone after an import, or after undoing one. It stays out of the bundle, and the export and the review name it.
