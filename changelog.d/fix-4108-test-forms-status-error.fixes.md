- `Brando.Test.save_form/4` saves a form without block fields or transformers, and `save_form/4` and `fill_form/4` set select and date inputs.

- A create form saved without a status marks the status in the heading as invalid, with its error beside it, until a status is chosen; `Brando.Test.form_errors/2` reports it.
