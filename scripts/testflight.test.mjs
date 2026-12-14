import assert from "node:assert/strict";
import test from "node:test";
import { run } from "./testflight.mjs";

const verify = ["verify", "0.1.0", "22"];
const ship = ["ship", "0.1.0", "22", "Try pinch-to-zoom on a PDF."];
const row = (id, attributes) => ({ id, attributes });

function fixture() {
    const state = {
        build: { version: "22", processingState: "VALID", expired: false, buildAudienceType: "APP_STORE_ELIGIBLE" },
        detail: { internalBuildState: "IN_BETA_TESTING", externalBuildState: "IN_BETA_TESTING", autoNotifyEnabled: true },
        review: "APPROVED",
        members: { team: ["a"], friends: ["b"], class: ["b"] },
        testers: ["a", "b"],
        assigned: new Set(["team", "friends", "class"]),
        writes: [],
    };
    state.request = async (path, method = "GET", data) => {
        const route = path.split("?")[0];
        if (method !== "GET") {
            state.writes.push([method, path, data]);
            if (path.endsWith("/relationships/builds")) state.assigned.add(path.split("/")[3]);
            if (path === "/v1/betaAppReviewSubmissions") {
                state.review = "WAITING_FOR_REVIEW";
                state.detail.externalBuildState = "IN_BETA_REVIEW";
            }
            return;
        }
        if (route === "/v1/apps") return { data: [row("app", { bundleId: "com.tobygodat.notator" })] };
        if (route === "/v1/builds") return {
            data: [row("exact", state.build)],
            included: [
                { type: "preReleaseVersions", attributes: { version: "0.1.0", platform: "IOS" } },
                { type: "buildBetaDetails", attributes: state.detail },
                { type: "betaBuildLocalizations", id: "en", attributes: { locale: "en-US", whatsNew: null } },
                { type: "betaAppReviewSubmissions", attributes: { betaReviewState: state.review } },
            ],
        };
        if (route === "/v1/apps/app/betaGroups") return {
            data: [row("team", { name: "Team", isInternalGroup: true }), row("friends", { name: "Friends", isInternalGroup: false })],
            links: { next: "/v1/page2" },
        };
        if (route === "/v1/page2") return { data: [row("class", { name: "Class", isInternalGroup: false })] };
        const group = route.split("/")[3];
        if (route.endsWith("/builds")) {
            // A matching number on an older version must not count.
            return { data: [row(state.assigned.has(group) ? "exact" : "older", { version: "22" })] };
        }
        if (route.endsWith("/betaTesters")) {
            const ids = group ? state.members[group] : state.testers;
            const rows = ids.map(id => row(id, { state: id === "b" ? "INVITED" : "INSTALLED" }));
            if (!group) rows.push(row("former", { state: "REVOKED" }));
            return { data: rows };
        }
        throw Error("Unexpected request " + path);
    };
    return state;
}

test("verify is read-only and ship repairs only missing exact IDs across pages", async () => {
    const f = fixture();
    f.assigned = new Set(["friends"]);
    await assert.rejects(run(verify, f.request), /Incomplete/);
    assert.equal(f.writes.length, 0);
    await run(ship, f.request);
    await run(ship, f.request);
    assert.deepEqual(f.writes, ["team", "class"].map(id => [
        "POST", `/v1/betaGroups/${id}/relationships/builds`, [{ type: "builds", id: "exact" }],
    ]));
});

test("ship submits a new build once and never claims pending review is live", async () => {
    const f = fixture();
    f.review = undefined;
    f.detail.autoNotifyEnabled = false;
    f.detail.externalBuildState = "READY_FOR_BETA_SUBMISSION";
    f.assigned.clear();
    await assert.rejects(run(ship.slice(0, 3), f.request), /What to Test/);
    assert.equal(f.writes.length, 0);
    await assert.rejects(run(ship, f.request), /WAITING_FOR_REVIEW/);
    await assert.rejects(run(ship, f.request), /WAITING_FOR_REVIEW/);
    assert.deepEqual(f.writes.map(w => w[1]), [
        "/v1/betaBuildLocalizations/en", "/v1/buildBetaDetails/exact",
        "/v1/betaGroups/team/relationships/builds", "/v1/betaGroups/friends/relationships/builds",
        "/v1/betaGroups/class/relationships/builds", "/v1/betaAppReviewSubmissions",
    ]);
    assert.equal(f.writes.at(-1)[2].relationships.build.data.id, "exact");
});

test("ineligible, expired, processing and mismatched builds never reach testers", async () => {
    for (const patch of [{ buildAudienceType: "INTERNAL_ONLY" }, { expired: true }, { processingState: "PROCESSING" }, { version: "21" }]) {
        const f = fixture();
        Object.assign(f.build, patch);
        f.assigned.clear();
        await assert.rejects(run(ship, f.request), /Cannot distribute|Expected one/);
        assert.equal(f.writes.length, 0);
    }
});

test("approval alone is insufficient and an empty internal group still needs the build", async () => {
    const f = fixture();
    f.detail.externalBuildState = "BETA_APPROVED";
    await assert.rejects(run(verify, f.request), /Incomplete/);
    f.detail.externalBuildState = "IN_BETA_TESTING";
    f.detail.internalBuildState = "READY_FOR_BETA_TESTING";
    await assert.rejects(run(verify, f.request), /Incomplete/);
    f.testers = ["b"];
    f.members.team = [];
    await run(verify, f.request);
    f.assigned.delete("team");
    await assert.rejects(run(verify, f.request), /Incomplete/);
});

test("an ungrouped tester blocks success without changing anyone's membership", async () => {
    const f = fixture();
    f.testers.push("ungrouped");
    await assert.rejects(run(ship, f.request), /1 current tester/);
    assert.equal(f.writes.length, 0);
});

test("a successful assignment response still requires confirmation from the group", async () => {
    const f = fixture();
    f.assigned.delete("class");
    const stale = (path, method, data) => method === "POST" ? undefined : f.request(path, method, data);
    await assert.rejects(run(ship, stale), /Incomplete/);
});
