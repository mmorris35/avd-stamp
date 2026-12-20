# twins

Deliberately failing tests. They are NOT part of the normal `terraform test` run (that run reads `tests/` only, not this subdirectory). CI runs them with `terraform test -test-directory=tests/twins` in a step that expects a non-zero exit, which proves the harness really fails a plan that should be refused. If this step ever passes, a guard has gone quiet.
