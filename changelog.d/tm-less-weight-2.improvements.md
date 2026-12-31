- The selects in the rows of a list read their options once for all the rows, when the entry opens and when one of the options is saved, if the options function leaves the form alone (`_form`).

- A closed select or multi-select keeps only its selected options, and reads the others when it is opened. An entry with 115 rows of four selects takes about 6 MB on the server, down from 40, and nothing is sent to the page when an option it doesn't show was saved.
