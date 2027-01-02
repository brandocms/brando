- Every variable of a block, a table row, a module and a table template has a key of its own. Where several have the same one, the last of them prints and keeps it, and the others become `photo__2`, `photo__3` and so on. So do those that an old revision, import or recovery copy brings in later, and those that something writes straight to the database, when their entry is opened in the editor or saved. An entry whose table has two such columns opens again in its form.
  Run `mix brando.gen.migrations` for `brando_262`, then `mix brando.migrate` before the new release starts.
  In a release, run `bin/my_app eval "MyApp.ReleaseTasks.migrate()"` from the new release.
  The migration logs which modules and table templates it has renamed variables in. Give them a key that says what they are for, or delete those that nothing reads.

- A module or a table template with two variables of the same key is refused when it is saved or pasted in, and the message names the key. Only the last of the two printed.

- The module editor no longer crashes when a variable is given the key that another one has.

- Pasting several modules at once into the module list imports them. The list crashed.

- A block gets a variable that its module has been given once, also when its entry is saved at the same moment, or the shared module is saved twice. It could get the variable twice.

- Activating a revision from before "Resolve blocks" put a variable in another one's place brings both back, each with its own key. The block got two with the same one.

- "Resolve blocks" and a save of an entry with one of the blocks wait for each other. One of them could fail. The same goes for activating a revision while its module is saved.
