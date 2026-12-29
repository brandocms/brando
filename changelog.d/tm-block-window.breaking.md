- A long entry's form holds the blocks an editor has come near, not all of them: admin scripts and LiveView tests that expect every block of an entry with more than 20 have to ask for them.
  In an admin script, set up a block when it is drawn instead of on load: `document.addEventListener('brando:block-mounted', ({ target, detail }) => …)`, where `detail.uid` is the block's uid.
  In a LiveView test, call `show_blocks(view, MyApp.Projects.Project)` before reading or filling a block further down.
