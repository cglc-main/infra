import { env } from "cloudflare:workers";

// R2's free tier per month (https://developers.cloudflare.com/r2/pricing/). GB taken as 10^9 bytes, the smaller
// reading. The guard trips at 90 %: analytics lag a few minutes and it runs every 5.
const FREE = { storageBytes: 10e9, classA: 1e6, classB: 10e6 };
const TRIP_AT = 0.9;
// Free operations; Class B are reads. Everything else counts as Class A, so an operation unknown here errs on the
// safe side.
const FREE_OPS = new Set(["DeleteObject", "DeleteBucket", "AbortMultipartUpload"]);
const isClassB = (op: string) => /^(Get|Head)/.test(op) || op === "UsageSummary";

const API = "https://api.cloudflare.com/client/v4";

async function cf(path: string, init: RequestInit = {}): Promise<any> {
	const res = await fetch(API + path, {
		...init,
		headers: { Authorization: `Bearer ${env.CF_API_TOKEN}`, "Content-Type": "application/json" },
	});
	const body: any = await res.json();
	if (!res.ok || body.success === false || body.errors?.length) {
		throw new Error(`${init.method ?? "GET"} ${path}: ${res.status} ${JSON.stringify(body.errors)}`);
	}
	return body;
}

// The last 31 days: at least the billing period so far, whatever day it starts on.
async function usage(now: Date) {
	const since = new Date(now.getTime() - 31 * 86400e3).toISOString();
	const query = `query($a: String!, $f: Time!, $t: Time!) { viewer { accounts(filter: { accountTag: $a }) {
		ops: r2OperationsAdaptiveGroups(limit: 10000, filter: { datetime_geq: $f, datetime_leq: $t }) {
			sum { requests } dimensions { actionType } }
		storage: r2StorageAdaptiveGroups(limit: 10000, filter: { datetime_geq: $f, datetime_leq: $t }) {
			max { payloadSize metadataSize } dimensions { bucketName date } }
	} } }`;
	const body = await cf("/graphql", {
		method: "POST",
		body: JSON.stringify({ query, variables: { a: env.ACCOUNT_ID, f: since, t: now.toISOString() } }),
	});
	const acc = body.data?.viewer?.accounts?.[0];
	if (!acc) throw new Error("GraphQL: no account in the answer");
	let classA = 0;
	let classB = 0;
	for (const g of acc.ops) {
		const op = g.dimensions.actionType;
		if (FREE_OPS.has(op)) continue;
		if (isClassB(op)) classB += g.sum.requests;
		else classA += g.sum.requests;
	}
	// Billed storage is the average of each day's peak; the guard looks at the latest day's peak (all buckets).
	const perDay = new Map<string, number>();
	for (const g of acc.storage) {
		const d = g.dimensions.date;
		perDay.set(d, (perDay.get(d) ?? 0) + g.max.payloadSize + g.max.metadataSize);
	}
	const latestDay = [...perDay.keys()].sort().at(-1);
	const storageBytes = latestDay ? perDay.get(latestDay)! : 0;
	return { classA, classB, storageBytes };
}

async function telegram(text: string) {
	const res = await fetch(`https://api.telegram.org/bot${env.TELEGRAM_BOT_TOKEN}/sendMessage`, {
		method: "POST",
		headers: { "Content-Type": "application/json" },
		body: JSON.stringify({ chat_id: env.TELEGRAM_CHAT_ID, text, parse_mode: "HTML" }),
	});
	if (!res.ok) console.error(`telegram: ${res.status} ${await res.text()}`);
}

async function run(now: Date) {
	const u = await usage(now);
	const over: string[] = [];
	if (u.storageBytes >= FREE.storageBytes * TRIP_AT) over.push(`хранилище ${(u.storageBytes / 1e9).toFixed(2)} ГБ`);
	if (u.classA >= FREE.classA * TRIP_AT) over.push(`Class A ${u.classA} за 31 день`);
	if (u.classB >= FREE.classB * TRIP_AT) over.push(`Class B ${u.classB} за 31 день`);
	console.log(JSON.stringify({ ...u, over }));
	if (over.length === 0) return;

	const path = `/accounts/${env.ACCOUNT_ID}/tokens/${env.GUARDED_TOKEN_ID}`;
	const token = (await cf(path)).result;
	if (token.status !== "active") return; // already tripped; switch.sh on turns it back on
	// PUT replaces the token: send it back whole, only the status changed.
	const { name, policies, condition, expires_on, not_before } = token;
	const update = Object.fromEntries(
		Object.entries({ name, policies, condition, expires_on, not_before, status: "disabled" }).filter(
			([, v]) => v != null,
		),
	);
	await cf(path, { method: "PUT", body: JSON.stringify(update) });
	await telegram(
		`🛑 <b>R2 guard</b>: токен ${token.name} отключён, R2 больше ничего не принимает.\n` +
			`Причина: ${over.join(", ")} (порог — 90 % бесплатного тарифа).\n` +
			`Бэкапы Postgres, Litestream, etcd и state tofu остановлены; WAL копится на диске Postgres (~1–2 суток).\n` +
			`Что делать: docs operations/r2-guard.md.`,
	);
}

export default {
	async scheduled(controller) {
		try {
			await run(new Date(controller.scheduledTime));
		} catch (e) {
			// A guard that cannot read the usage does not know whether to trip: say so, at most once an hour, and fail
			// the invocation, which the cluster's alert on the guard's errors sees.
			if (new Date(controller.scheduledTime).getUTCMinutes() < 5) {
				await telegram(`⚠️ <b>R2 guard</b> не может проверить расход R2: ${String(e).slice(0, 500)}`);
			}
			throw e;
		}
	},
} satisfies ExportedHandler;
