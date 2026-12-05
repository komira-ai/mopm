import { main } from './main';

// The bundle's entry (dist/ops/remove-login-link/bin.js): see service/docs/runbook.md, "Removing a login link". Nothing else is here.
main(process.argv.slice(2)).then((code) => process.exit(code));
