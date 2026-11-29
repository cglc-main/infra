// The R2 guard: R2 has no spending cap, so this Worker is the cap. Every 5 minutes it reads the account's R2 usage
// (GraphQL analytics, the last 31 days) and, at 90 % of the free tier, disables the S3 token cglc-r2-s3. Requests
// rejected with 401 are not billed: every client of the bucket stops (backups, Litestream, etcd, tofu state) and the
// bill stops growing. Docs: operations/r2-guard.md in cglc-main/docs.
//
// Workers Free plan: over its limits a Worker fails, it is never billed. Not deployed by CI (its token can disable
// other tokens): `npm ci && npx cf deploy` from here, with the secrets in the docs.
import { bindings, defineConfig, triggers } from "cf/config";
import * as entrypoint from "./src/index.ts" with { type: "cf-worker" };

export default defineConfig({
	worker: {
		name: "cglc-r2-guard",
		compatibilityDate: "2026-10-01",
		entrypoint,
		triggers: [triggers.scheduled({ schedule: "*/5 * * * *" })],
		// Cron only: no URL anyone could call (it has no fetch handler, and its errors raise R2GuardFailing).
		workersDev: false,
		previewUrls: false,
		env: {
			ACCOUNT_ID: bindings.text("e6a72845a55a3840d8b52c2d7fdf3004"),
			// cglc-r2-s3: the only token with access to cglc-bucket.
			GUARDED_TOKEN_ID: bindings.text("6ceccbd526c1578f3fc74680793ac25c"),
			// cglc-r2-guard: Account Analytics Read and Account API Tokens Write.
			CF_API_TOKEN: bindings.secret(),
			TELEGRAM_BOT_TOKEN: bindings.secret(),
			TELEGRAM_CHAT_ID: bindings.secret(),
		},
	},
});
