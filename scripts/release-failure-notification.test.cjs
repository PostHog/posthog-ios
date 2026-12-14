const assert = require('node:assert/strict');
const test = require('node:test');
const notify = require('./release-failure-notification.cjs');

function notifyFor(jobs, conclusion) {
    return notify({
        github: { rest: { actions: {} }, paginate: async () => jobs },
        context: {
            repo: { owner: 'PostHog', repo: 'posthog-ios' },
            payload: { workflow_run: { conclusion, run_attempt: 1 } },
        },
        channel: 'releases',
    });
}

function notification(tag, release, conclusion = 'success') {
    return notifyFor([{
        name: 'Bump version and publish release',
        conclusion,
        steps: [
            { name: 'Tag and push to GitHub', conclusion: tag },
            { name: 'Create GitHub release', conclusion: release },
        ],
    }, { name: 'Notify Slack - Released', conclusion: 'skipped' }], conclusion);
}

test('suppresses a rejected release only when the rejection was announced', async () => {
    const rejected = { name: 'Bump version and publish release', conclusion: 'failure', steps: [] };
    const reply = {
        name: 'Notify Slack - Rejected',
        conclusion: 'success',
        steps: [{ name: 'Notify Slack - Rejected', conclusion: 'success' }],
    };
    assert.equal(await notifyFor([rejected, reply], 'failure'), null);
    assert.match((await notifyFor([rejected], 'failure')).text, /Release process failed/);
});

test('alerts when the release was created but the Slack notification was skipped', async () => {
    const alert = await notification('success', 'success');
    assert.ok(alert);
    assert.match(alert.text, /released Slack notification did not run/);
});

test('does not expect a Slack announcement when there was nothing to release', async () => {
    assert.equal(await notification('skipped', 'skipped'), null);
});

test('reports that SwiftPM is already live if GitHub release creation fails', async () => {
    const alert = await notification('success', 'failure', 'failure');
    assert.match(alert.text, /SwiftPM tag published/);
});

test('does not report a published version if pushing the tag failed', async () => {
    const alert = await notification('failure', 'skipped', 'failure');
    assert.match(alert.text, /Release process failed/);
});
