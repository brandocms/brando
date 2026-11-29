- `mix brando.migrate55` adds the `sort_param:` and `drop_param:` a many-subform's relation lacks, so its rows keep their drag handle and remove button, and `mix brando.doctor` lists the relations still missing one.
  Rerun `mix brando.migrate55`, or add `sort_param: :sort_<name>_ids, drop_param: :drop_<name>_ids` to each relation the doctor names.
