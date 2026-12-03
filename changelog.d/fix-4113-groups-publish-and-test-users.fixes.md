- In groups mode, `Brando.Test.insert_user/1` and `log_in_as/2` with a role (`:superuser` by default) put the user in the group the role stands for, so `insert_entry/3` without `user:` no longer fails with `:forbidden`; `permissions:` still gives only the keys listed.

- In groups mode, an entry type whose Blueprint declares `attribute :status, :status` without `trait :status` has a `publish` permission, so superusers and the groups granted it can publish its entries again.
  Grant the new `…publish` key in the group editor to each group that should publish these entries: existing groups, the presets an earlier `mix brando.authorization.migrate` created included, keep the grants they have, and a preset created from now on gets it as for a type with the trait.
  A group configuration exported before this release holds no such key, and importing it replaces a group's grants: export it again after granting the key.
