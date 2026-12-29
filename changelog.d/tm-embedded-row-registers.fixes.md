- Editors who add, move, remove or fill in rows of the same `embeds_many` or `embeds_one` at once all keep their changes, also when they save at the same time.

- A row a colleague removed no longer comes back because you had typed in it; the form shows you your text to copy or discard.

- An upload into an embedded row that a colleague moved or saved meanwhile arrives in that row.

- Settings screens open in two tabs or by two editors share their fields as entry forms do.

- Saving the identity stores opening hours for the days someone has entered them for, and no longer 09:00–17:00 for every day. A closed day keeps its hours.
  An identity saved as a local business, restaurant, art gallery or employment agency can hold hours nobody entered. Check them under Identity, as they are published as structured data.
  In code that reads `type_config.opening_hours_specification`, compare `closed` with `"true"`: it is always a string, also where a seed stored a boolean. A day without hours is not in the map.

- The color picker can pick a color again after it was cleared, and picks nothing when it is only opened.
