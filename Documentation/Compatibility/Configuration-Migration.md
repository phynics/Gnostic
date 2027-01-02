# Operator configuration migration

Gnostic 0.7.0 removed `gnostic config migrate`. To convert a 0.4.2 manifest,
[follow the 0.6.0 instructions](https://github.com/phynics/Gnostic/blob/0.6.0/Documentation/Compatibility/Configuration-Migration.md)
with a Gnostic 0.6.0 build, then start 0.7.0. The instructions cover the preview,
the backup and the rollback. 0.7.0 refuses a manifest that has an
[old key](0.7.0.md#removed-old-command-names-config-migrate-and-acp-profiles)
and does not change the file.
