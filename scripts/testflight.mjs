import { execFileSync } from "node:child_process";
import { sign } from "node:crypto";
import { pathToFileURL } from "node:url";

const origin = "https://api.appstoreconnect.apple.com";
const bundle = "com.tobygodat.notator";

function appleClient() {
    const read = (cmd, ...args) => execFileSync(cmd, args, { encoding: "utf8" }).trim();
    const service = process.env.ASC_KEYCHAIN_SERVICE ||
        read("git", "config", "--local", "--get", "notator.ascKeychainService");
    const field = name => read("/usr/bin/security", "find-generic-password", "-s", service, "-a", name, "-w");
    const encode = obj => Buffer.from(JSON.stringify(obj)).toString("base64url");
    const now = Math.floor(Date.now() / 1000);
    const header = encode({ alg: "ES256", kid: field("key-id"), typ: "JWT" });
    const payload = encode({ iss: field("issuer-id"), iat: now - 10, exp: now + 600, aud: "appstoreconnect-v1" });
    const input = header + "." + payload;
    const signature = sign("sha256", Buffer.from(input), {
        key: Buffer.from(field("p8"), "base64"), dsaEncoding: "ieee-p1363",
    }).toString("base64url");

    return async (path, method = "GET", data) => {
        const url = new URL(path, origin);
        if (url.origin !== origin || !url.pathname.startsWith("/v1/")) throw Error("Unexpected App Store Connect URL");
        const response = await fetch(url, {
            method, redirect: "error", signal: AbortSignal.timeout(30000),
            headers: { Authorization: "Bearer " + input + "." + signature, "Content-Type": "application/json" },
            body: data && JSON.stringify({ data }),
        });
        if (response.status === 204) return;
        const result = await response.json();
        if (!response.ok) throw Error(response.status + " " + result.errors.map(e => e.detail).join(", "));
        return result;
    };
}

async function list(request, path) {
    const rows = [];
    while (path) {
        const page = await request(path);
        rows.push(...page.data);
        path = page.links?.next;
        if (!path && page.meta?.paging?.total > rows.length) throw Error("Incomplete TestFlight listing");
    }
    return rows;
}

async function findBuild(request, app, version, number) {
    const result = await request(`/v1/builds?filter[app]=${app}&filter[version]=${number}` +
        `&filter[preReleaseVersion.version]=${version}&filter[preReleaseVersion.platform]=IOS` +
        "&include=preReleaseVersion,buildBetaDetail,betaAppReviewSubmission,betaBuildLocalizations");
    const build = result.data[0];
    const related = type => result.included?.find(r => r.type === type)?.attributes;
    const release = related("preReleaseVersions");
    if (result.data.length !== 1 || build.attributes.version !== number ||
        release?.version !== version || release.platform !== "IOS") {
        throw Error(`Expected one processed Notator iOS build ${version} (${number})`);
    }
    const { processingState, expired, buildAudienceType } = build.attributes;
    if (processingState !== "VALID" || expired !== false || buildAudienceType !== "APP_STORE_ELIGIBLE") {
        throw Error(`Cannot distribute to everyone (${processingState}, ${buildAudienceType}, expired=${expired})`);
    }
    const detail = related("buildBetaDetails");
    if (!detail) throw Error("App Store Connect has no testing status for this build yet");
    return {
        id: build.id, detail,
        review: related("betaAppReviewSubmissions")?.betaReviewState,
        notes: result.included.find(r => r.type === "betaBuildLocalizations" && r.attributes.locale === "en-US"),
    };
}

async function audience(request, app, build) {
    const groups = await list(request, `/v1/apps/${app}/betaGroups?limit=100`);
    if (!groups.some(g => g.attributes.isInternalGroup === false)) throw Error("No external TestFlight group found");
    const testers = await list(request, `/v1/betaTesters?filter[apps]=${app}&fields[betaTesters]=state&limit=100`);
    const active = new Set(testers.filter(t => t.attributes.state !== "REVOKED").map(t => t.id));
    const missing = new Set(active);
    const targets = [];
    for (const { id, attributes } of groups) {
        const path = "/v1/betaGroups/" + id;
        const builds = await list(request, path + "/builds?fields[builds]=version&limit=100");
        const members = await list(request, path + "/betaTesters?fields[betaTesters]=state&limit=100");
        const current = members.filter(t => active.has(t.id) && t.attributes.state !== "REVOKED");
        for (const member of current) missing.delete(member.id);
        targets.push({
            id, name: attributes.name, internal: attributes.isInternalGroup,
            present: builds.some(b => b.id === build.id),
            count: current.length,
        });
    }
    if (missing.size) throw Error(`${missing.size} current tester(s) belong to no Notator group. Check membership in TestFlight.`);
    if (!active.size) throw Error("No current testers found");
    return { targets, count: active.size };
}

async function distribute(request, build, targets, text) {
    const { id, detail, notes } = build;
    const relationship = { build: { data: { type: "builds", id } } };
    if (build.review === "REJECTED") throw Error("TestFlight review rejected this build");
    const submit = !build.review && detail.externalBuildState === "READY_FOR_BETA_SUBMISSION";
    if (submit) {
        if (!notes?.attributes.whatsNew?.trim()) {
            if (!text?.trim() || text.trim() === "What to test") throw Error("Provide What to Test notes for this new build");
            const type = "betaBuildLocalizations";
            const attributes = { whatsNew: text.trim() };
            if (notes) {
                await request("/v1/" + type + "/" + notes.id, "PATCH", { type, id: notes.id, attributes });
            } else {
                await request("/v1/" + type, "POST", {
                    type, attributes: { ...attributes, locale: "en-US" }, relationships: relationship,
                });
            }
        }
        if (!detail.autoNotifyEnabled) {
            await request("/v1/buildBetaDetails/" + id, "PATCH", {
                type: "buildBetaDetails", id, attributes: { autoNotifyEnabled: true },
            });
        }
    }
    for (const group of targets) {
        if (group.present) continue;
        await request(`/v1/betaGroups/${group.id}/relationships/builds`, "POST", [{ type: "builds", id }]);
        console.log("Added to " + group.name);
    }
    if (submit) {
        await request("/v1/betaAppReviewSubmissions", "POST", {
            type: "betaAppReviewSubmissions", relationships: relationship,
        });
    }
}

export async function run(args, request) {
    const [action, version, number, notes] = args;
    if (!["verify", "ship"].includes(action) || !/^\d+(\.\d+){0,2}$/.test(version) ||
        !/^\d+(\.\d+){0,2}$/.test(number) || args.length > (action === "verify" ? 3 : 4)) {
        throw Error('Usage: node scripts/testflight.mjs verify VERSION BUILD | ship VERSION BUILD ["What to test"]');
    }
    request ??= appleClient();
    const apps = await list(request, "/v1/apps?filter[bundleId]=" + bundle + "&fields[apps]=bundleId");
    if (apps.length !== 1 || apps[0].attributes.bundleId !== bundle) throw Error("Cannot identify Notator");
    const app = apps[0].id;
    let build = await findBuild(request, app, version, number);
    if (action === "ship") {
        const { targets } = await audience(request, app, build);
        await distribute(request, build, targets, notes);
        const fresh = await findBuild(request, app, version, number);
        if (fresh.id !== build.id) throw Error("Build ID changed during distribution");
        build = fresh;
    }

    const { targets, count } = await audience(request, app, build);
    const { internalBuildState, externalBuildState } = build.detail;
    for (const group of targets) {
        console.log(`${group.name} (${group.count} ${group.count === 1 ? "tester" : "testers"}) — ${group.present ? "assigned" : "missing"}`);
    }
    const internalTesters = targets.some(g => g.internal && g.count > 0);
    if (targets.some(g => !g.present) || build.review !== "APPROVED" || externalBuildState !== "IN_BETA_TESTING" ||
        (internalTesters && internalBuildState !== "IN_BETA_TESTING")) {
        throw Error(`Incomplete distribution. Review ${build.review ?? "not submitted"}, external ${externalBuildState}, internal ${internalBuildState}`);
    }
    console.log(`Verified Notator ${version} (${number}) across ${targets.length} groups. Tester count including invitations is ${count}.`);
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
    run(process.argv.slice(2)).catch(error => {
        console.error(error.message);
        process.exitCode = 1;
    });
}
