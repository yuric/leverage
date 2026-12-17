"""Exercise operator jobs against legacy and gateway ECS task definitions."""
import json
from pathlib import Path
import runpy
import unittest

release = runpy.run_path(str(Path(__file__).with_name('test_release.py')))
DIGEST, IMAGE, OTHER = (release[key] for key in ('DIGEST', 'IMAGE', 'OTHER'))

AWS = '''#!/usr/bin/env python3
import json, os, sys

args = sys.argv[1:]
env = os.environ
action = tuple(args[4:6])
if action == ('ecs', 'describe-task-definition'):
    reply = env['JOB_DEFINITION']
elif action == ('ecs', 'register-task-definition'):
    reply = 'operator-job:2'
elif action == ('ecs', 'wait') and env.get('WAIT_TIMEOUT'):
    reply = ''
    with open(env['CALLS']) as log:
        first_wait = not any('wait' in json.loads(line) for line in log)
elif action == ('ecs', 'describe-tasks') and '--query' in args:
    reply = env.get('TASK_STATUS', 'RUNNING')
elif action == ('ecs', 'run-task') and env.get('RUN_FAILS'):
    reply = json.dumps({'tasks': [], 'failures': [{'reason': 'fixture failure'}]})
else:
    standin = env['AWS_RELEASE_STANDIN']
    os.execv(standin, [standin, *args])
with open(env['CALLS'], 'a') as log:
    print(json.dumps(['aws', *args]), file=log)
print(reply)
if action == ('ecs', 'wait') and first_wait:
    sys.exit(255)
'''


class JobTest(unittest.TestCase):
    invoke = release['ReleaseTest'].invoke
    history = release['ReleaseTest'].history

    def setUp(self):
        release['ReleaseTest'].setUp(self)
        standins = self.root / '.git/operator-standins'
        standins.mkdir()
        aws = standins / 'aws'
        aws.write_text(AWS)
        aws.chmod(0o755)
        self.env['PATH'] = f"{standins}:{self.env['PATH']}"
        self.env['AWS_RELEASE_STANDIN'] = str(self.root / 'aws')
        self.web = {'name': 'web', 'image': IMAGE.replace(DIGEST, OTHER), 'essential': True,
                    'healthCheck': {'command': ['CMD', 'probe']},
                    'environment': [{'name': 'PGUSER', 'value': 'leverage_app'}],
                    'secrets': [{'name': 'PGPASSWORD', 'valueFrom': 'database-secret-ref'}]}
        self.adapter = {'name': 'adapter', 'image': release['ADAPTER'], 'essential': True,
                        'secrets': [{'name': 'ORIGIN_KEY', 'valueFrom': 'gateway-secret-ref'}]}
        self.definition = {'family': 'leverage-accounts-production-web',
                           'taskDefinitionArn': 'web:1', 'revision': 1, 'status': 'ACTIVE',
                           'networkMode': 'awsvpc', 'taskRoleArn': 'web-role',
                           'executionRoleArn': 'execution-role',
                           'containerDefinitions': [self.web, self.adapter]}

    def run_job(self, *args, **settings):
        return self.invoke('run-job.sh', *args,
                           JOB_DEFINITION=json.dumps({'taskDefinition': self.definition}), **settings)

    def calls_for(self, action):
        return [call for call in self.history() if call[5:7] == ['ecs', action]]

    def assert_job_definition(self, image):
        registrations = self.calls_for('register-task-definition')
        self.assertEqual(1, len(registrations), 'expected one isolated job revision')
        call, = registrations
        registered = json.loads(call[call.index('--cli-input-json') + 1])
        web = {key: value for key, value in self.web.items() if key != 'healthCheck'}
        self.assertEqual([{**web, 'image': image}], registered['containerDefinitions'])
        self.assertNotIn('gateway-secret-ref', json.dumps(registered))
        for key in ('networkMode', 'taskRoleArn', 'executionRoleArn'):
            self.assertEqual(self.definition[key], registered[key])
        self.assertNotIn('taskDefinitionArn', registered)
        self.assertNotIn('revision', registered)
        self.assertNotIn('status', registered)
        self.assertNotEqual(self.definition['family'], registered['family'])
        run, = self.calls_for('run-task')
        self.assertEqual('operator-job:2', run[run.index('--task-definition') + 1])
        deregister, = self.calls_for('deregister-task-definition')
        self.assertEqual('operator-job:2', deregister[deregister.index('--task-definition') + 1])
        self.assertEqual(deregister, self.history()[-1])

    def test_gateway_candidate_jobs_run_only_verified_web_image(self):
        for action in ('migrate', 'check'):
            with self.subTest(action=action):
                result = self.run_job(action, self.sha, DIGEST)
                self.assertEqual(0, result.returncode, result.stderr)
                self.assertIn(['ci', self.sha], self.history())
                self.assert_job_definition(IMAGE)

    def test_gateway_check_uses_deployed_web_image_without_ci(self):
        self.definition['containerDefinitions'].reverse()
        result = self.run_job('check', GREEN='0')
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertNotIn(['ci', self.sha], self.history())
        self.assert_job_definition(self.web['image'])

    def test_jobs_refuse_unknown_or_duplicate_containers(self):
        for containers in ([self.adapter], [self.web, self.web], [self.web, self.adapter, self.adapter],
                           [self.web, {**self.adapter, 'name': 'other'}]):
            self.definition['containerDefinitions'] = containers
            for args in (('migrate', self.sha, DIGEST), ('check',)):
                with self.subTest(names=[container['name'] for container in containers], args=args):
                    result = self.run_job(*args)
                    self.assertNotEqual(0, result.returncode)
                    self.assertFalse(self.calls_for('register-task-definition'))
                    self.assertFalse(self.calls_for('run-task'))

    def test_make_admin_cleans_up_override_and_revision_even_when_launch_fails(self):
        for settings in ({}, {'RUN_FAILS': '1'}):
            with self.subTest(launch_fails=bool(settings)):
                email = 'operator@example.invalid'
                result = self.run_job('make-admin', EMAIL=email, **settings)
                self.assertEqual(not settings, result.returncode == 0, result.stderr)
                self.assert_job_definition(self.web['image'])
                run, = self.calls_for('run-task')
                override = run[run.index('--overrides') + 1]
                self.assertTrue(override.startswith('file://'))
                self.assertFalse(Path(override.removeprefix('file://')).exists())
                self.assertNotIn(email, result.stdout + result.stderr)

    def test_long_billing_job_waits_for_same_task_and_deregisters_revision(self):
        result = self.run_job('backfill-billing-history', WAIT_TIMEOUT='1')
        self.assertEqual(0, result.returncode, result.stderr)
        self.assert_job_definition(self.web['image'])
        waits = self.calls_for('wait')
        self.assertEqual(2, len(waits))
        self.assertEqual(waits[0], waits[1])


if __name__ == '__main__':
    unittest.main()
