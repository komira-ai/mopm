# The registration records

One record per stage, for an administrator of the central registry to register mopm's stages as apps
(docs/design/central-login-and-notifications.md, section 2, and rollout section 6): `beta.json` is `mopm-beta`,
`gamma.json` is `mopm-gamma`, `prod.json` is `mopm`. Nothing in this repository reads them at run time or registers
them; they are data for that registration.

- They differ only in `name`, `display_name`, `url` and `health_url`. The `url` and `health_url` are the stage's site and
  its API's health route, from `service/config/<stage>.json`.
- `notification_kinds` are the eight kinds the notifier publishes: the five alarm kinds (`service/lambda/fn_notifier/src/alarm.json`)
  and the three account notice kinds, `info` (`service/lambda/fn_notifier/src/account.json`); a kind missing from a record
  makes the notification service answer 422.
- `settings` is empty: mopm's values are its stage configuration.
- The values in angle brackets are placeholders the administrator fills in: the environment, the organization, the owner
  and the stage's public key (`x`, `y`). The private key is never here; it is written into the secret
  `mopm/<stage>/app-credential-key` by an operator.

`service/infra/stacks/test/registration.test.ts` holds the records to these rules.
