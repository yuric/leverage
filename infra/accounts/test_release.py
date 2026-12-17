"""Exercise the accounts operator commands against fake CI, ECR, Docker and ECS."""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
DIGEST = "sha256:" + "a" * 64
OTHER = "sha256:" + "b" * 64
STACK = "leverage-accounts-production"
IMAGE = "138035228493.dkr.ecr.us-east-1.amazonaws.com/" + STACK + "@" + DIGEST
ADAPTER = "nginx:fixture@" + OTHER
ARN = "arn:aws:cloudformation:us-east-1:138035228493:changeSet/release/test"

STANDIN = '''#!/usr/bin/env python3
import io, json, os, sys, tarfile
from pathlib import Path
cmd = Path(sys.argv[0]).name
args = sys.argv[1:]
env = os.environ
with open(env['CALLS'], 'a') as log:
    print(json.dumps([cmd, *args]), file=log)
def after(flag): return args[args.index(flag) + 1]
def emit(value): print(json.dumps(value))
if cmd == 'docker':
    if args[:2] == ['buildx', 'build']:
        files = tarfile.open(fileobj=io.BytesIO(sys.stdin.buffer.read())).getnames()
        assert 'Dockerfile' in files and '.dockerignore' in files and 'ignored' not in files
        assert after('--label') == 'org.opencontainers.image.revision=' + env['SHA']
        Path(after('--metadata-file')).write_text(json.dumps({'containerimage.digest':env['BUILT']}))
    elif args[:2] == ['image', 'inspect']:
        assert args[-1] == env['IMAGE']
        print('linux/arm64 ' + env['LABEL'])
    elif args[:1] == ['pull']:
        assert after('--platform') == 'linux/arm64' and args[-1] == env['IMAGE']
    else: sys.exit(23)
else:
    args = args[4:]  # --profile, value, --region, value
    action = ' '.join(args[:2])
    if action == 'sts get-caller-identity': print('138035228493')
    elif action == 'ecr describe-repositories': print(env['MUTABILITY'])
    elif action == 'ecr describe-images':
        assert after('--image-ids') == 'imageTag=' + env['SHA']
        print(env['TAG_DIGEST'])
    elif action == 'cloudformation describe-change-set' and '--include-property-values' in args:
        assert after('--change-set-name') == env['ARN']
        emit(json.loads(env['DETAILED']))
    elif action == 'cloudformation describe-change-set' and 'CANDIDATE' in env: emit(json.loads(env['CANDIDATE']))
    elif action == 'cloudformation describe-change-set':
        emit({'ChangeSetId': env['ARN'], 'StackName': env['STACK'], 'Parameters':
              [{'ParameterKey':'ImageDigest','ParameterValue':env['SET_DIGEST']}]})
    elif action == 'cloudformation get-template':
        assert after('--template-stage') == 'Original' and after('--change-set-name') == env['ARN']
        emit({'TemplateBody':env['TEMPLATE']})
    elif action == 'cloudformation execute-change-set': pass
    elif action == 'cloudformation describe-stacks' and 'CURRENT' in env: emit(json.loads(env['CURRENT']))
    elif action == 'cloudformation describe-stacks' and '--query' not in args:
        emit({'Stacks':[{'StackStatus':'REVIEW_IN_PROGRESS','Parameters':[]}]})
    elif action == 'cloudformation describe-stacks': print('deployed')
    elif action == 'ecs describe-services': emit(json.loads(env['SERVICES']))
    elif action == 'ecs describe-task-definition':
        bootstrap = env.get('BOOTSTRAP')
        containers = [{'name':'bootstrap' if bootstrap else 'web','image':env['DEPLOYED_IMAGE']}]
        containers.extend(json.loads(env.get('SIDECARS', '[]')))
        emit({'taskDefinition':{'family':'web','containerDefinitions':containers}})
    elif action == 'ecs register-task-definition':
        obj = json.loads(after('--cli-input-json'))
        assert obj['containerDefinitions'][0]['image'] == env['IMAGE']
        print('new-task')
    elif action == 'logs filter-log-events':
        assert after('--log-group-name') == '/leverage/accounts/production'
        assert after('--filter-pattern') == '"ACCOUNT_DELETED"'
        emit(json.loads(env.get('LOGGED', '[]')))
    elif action == 'ecs run-task':
        overrides = after('--overrides')
        if overrides.startswith('file://'): overrides = Path(overrides[7:]).read_text()
        with open(env['CALLS'], 'a') as log: print(json.dumps(['overrides', json.loads(overrides)]), file=log)
        emit({'tasks':[{'taskArn':'running'}]})
    elif action == 'ecs describe-tasks': emit({'tasks':[{'containers':[{'exitCode':0}]}]})
    elif action not in ('ecs deregister-task-definition','ecs wait'): sys.exit(24)
'''


class ReleaseTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.infra = self.root / 'infra/accounts'
        self.infra.mkdir(parents=True)
        for name in ('service.yaml', 'run-job.sh', 'release.sh'):
            path = HERE / name
            if path.exists():
                shutil.copy2(path, self.infra)
        scripts = self.root / 'scripts'
        scripts.mkdir()
        (scripts / 'require_main_ci.py').write_text(
            "import os,sys,json\nwith open(os.environ['CALLS'],'a') as f: "
            "print(json.dumps(['ci',*sys.argv[1:]]),file=f)\n"
            "sys.exit(0 if os.environ['GREEN']=='1' and sys.argv[-1] in (os.environ['SHA'],os.environ.get('TEMPLATE_SHA')) and sys.argv[-1]!=os.environ.get('RED_SHA') else 9)\n")
        context = self.root / 'accounts'
        context.mkdir()
        shutil.copy2(HERE.parent.parent / 'accounts/.dockerignore', context / '.dockerignore')
        (context / 'Dockerfile').write_text('FROM scratch\n')
        (context / '.gitignore').write_text('ignored\n')
        (context / 'ignored').write_text('must not enter release')
        for cmd in ('docker', 'aws'):
            path = self.root / cmd
            path.write_text(STANDIN)
            path.chmod(0o755)
        def git(*args):
            return subprocess.check_output(['git', *args], cwd=self.root, text=True).strip()
        git('init', '-q')
        git('add', '.')
        git('-c', 'user.name=Test', '-c', 'user.email=test@example.invalid',
            '-c', 'commit.gpgsign=false', 'commit', '-qm', 'fixture')
        self.sha = git('rev-parse', 'HEAD')
        self.calls = self.root / '.git/calls'
        self.env = dict(os.environ, PATH=f"{self.root}:{os.environ['PATH']}", AWS_PROFILE='fixture',
                        SHA=self.sha, GREEN='1', BUILT=DIGEST, TAG_DIGEST=DIGEST, LABEL=self.sha,
                        MUTABILITY='IMMUTABLE', IMAGE=IMAGE, DEPLOYED_IMAGE=IMAGE, ARN=ARN, STACK=STACK,
                        TEMPLATE=(self.infra / 'service.yaml').read_text(), SET_DIGEST=DIGEST,
                        CALLS=str(self.calls))

    def invoke(self, script, *args, **settings):
        self.calls.write_text('')
        return subprocess.run(['bash', self.infra / script, *args], cwd=self.root,
                              env={**self.env, **settings}, capture_output=True, text=True)

    def history(self):
        return [json.loads(line) for line in self.calls.read_text().splitlines()]

    def test_release_uses_pushed_build_digest_and_archived_commit(self):
        result = self.invoke('release.sh', 'build', self.sha)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(DIGEST, result.stdout.strip())
        self.assertIn(['ci', self.sha], self.history())
        build = next(c for c in self.history() if c[1:3] == ['buildx', 'build'])
        self.assertIn('--push', build)
        self.assertIn('linux/arm64', build)
        self.assertIn(IMAGE.split('@')[0] + ':' + self.sha, build)

    def test_build_must_match_ecr(self):
        result = self.invoke('release.sh', 'build', self.sha, TAG_DIGEST=OTHER)
        self.assertNotEqual(0, result.returncode)
        self.assertIn('buildx', str(self.history()))

    def test_ordinary_release_cannot_change_ingress(self):
        original = {'ParameterKey': 'IngressPhase', 'ParameterValue': 'retired'}
        current = {'Stacks': [{'StackStatus': 'UPDATE_COMPLETE', 'Parameters': [original]}]}
        for ingress, allowed in [(dict(original, ParameterValue='alb'), False),
                                 ({'ParameterKey': 'IngressPhase', 'UsePreviousValue': True}, True),
                                 (original, True), (None, False)]:
            params = [{'ParameterKey': 'ImageDigest', 'ParameterValue': DIGEST}]
            if ingress:
                params.append(ingress)
            candidate = {'ChangeSetId': ARN, 'StackName': STACK, 'Parameters': params}
            result = self.invoke('release.sh', 'apply', self.sha, DIGEST, ARN,
                                 CURRENT=json.dumps(current), CANDIDATE=json.dumps(candidate))
            self.assertEqual(allowed, result.returncode == 0, result.stderr)
            self.assertEqual(allowed, 'execute-change-set' in str(self.history()))

    def test_ordinary_release_cannot_reset_network_mode(self):
        old = {'ParameterKey': 'YcNetworkMode', 'ParameterValue': 'asleep'}
        current = {'Stacks': [{'StackStatus': 'UPDATE_COMPLETE', 'Parameters': [old]}]}
        for mode, allowed in [(dict(old, ParameterValue='awake'), False), (None, False),
                              ({'ParameterKey': 'YcNetworkMode', 'UsePreviousValue': True}, True),
                              (old, True)]:
            params = [{'ParameterKey': 'ImageDigest', 'ParameterValue': DIGEST}]
            if mode:
                params.append(mode)
            candidate = {'ChangeSetId': ARN, 'StackName': STACK, 'Parameters': params}
            result = self.invoke('release.sh', 'apply', self.sha, DIGEST, ARN,
                                 CURRENT=json.dumps(current), CANDIDATE=json.dumps(candidate))
            self.assertEqual(allowed, result.returncode == 0, result.stderr)
            self.assertEqual(allowed, 'execute-change-set' in str(self.history()))

    def test_service_applies_only_verified_change_set(self):
        result = self.invoke('release.sh', 'apply', self.sha, DIGEST, ARN)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertIn(['ci', self.sha], self.history())
        self.assertIn('execute-change-set', self.history()[-1])
        self.assertIn(ARN, self.history()[-1])

    def test_wrong_ci_digest_label_repository_stack_or_template_refuses_execution(self):
        for settings in ({'GREEN':'0'}, {'TAG_DIGEST':OTHER}, {'LABEL':'wrong'}, {'MUTABILITY':'MUTABLE'},
                         {'STACK':'other'}, {'SET_DIGEST':OTHER}, {'TEMPLATE':'other'},
                         {'TEMPLATE':self.env['TEMPLATE'] + '\n'}):
            with self.subTest(field=next(iter(settings))):
                result = self.invoke('release.sh', 'apply', self.sha, DIGEST, ARN, **settings)
                self.assertNotEqual(0, result.returncode)
                self.assertNotIn('execute-change-set', str(self.history()))
                self.assertIn(['ci', self.sha], self.history())

    def ingress_fixture(self, adapter_pin=ADAPTER):
        # Hashing the image revision's template must fail this positive case.
        service = self.infra / 'service.yaml'
        self.env['TEMPLATE'], count = re.subn(r'Image: nginx:[^\s]+', 'Image: ' + adapter_pin, service.read_text())
        self.assertEqual(1, count)
        self.env['TEMPLATE'] += '# reviewed ingress template\n'
        service.write_text(self.env['TEMPLATE'])
        subprocess.run(['git', 'add', 'infra/accounts/service.yaml'], cwd=self.root, check=True)
        subprocess.run(['git', '-c', 'user.name=Test', '-c', 'user.email=test@example.invalid',
                        '-c', 'commit.gpgsign=false', 'commit', '-qm', 'template'],
                       cwd=self.root, check=True)
        template = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=self.root, text=True).strip()
        stack_id = f'arn:aws:cloudformation:us-east-1:138035228493:stack/{STACK}/id'
        current = {'StackId': stack_id, 'StackName': STACK, 'StackStatus': 'UPDATE_COMPLETE',
                   'Parameters': [{'ParameterKey': 'ImageDigest', 'ParameterValue': DIGEST},
                                  {'ParameterKey': 'DesiredCount', 'ParameterValue': '1'}]}
        candidate = {'ChangeSetId': ARN, 'StackId': stack_id, 'StackName': STACK,
                     'Status': 'CREATE_COMPLETE', 'ExecutionStatus': 'AVAILABLE',
                     'Parameters': [*current['Parameters'],
                                    {'ParameterKey': 'IngressPhase', 'ParameterValue': 'dual'}],
                     'Changes': [{'Type': 'Resource', 'ResourceChange': {
                         'Action': 'Modify', 'LogicalResourceId': 'WebService',
                         'ResourceType': 'AWS::ECS::Service', 'Replacement': 'False'}}]}
        self.env.update(TEMPLATE_SHA=template, SERVICES=json.dumps({'failures': [], 'services': [{
            'serviceName': 'leverage-accounts-web', 'status': 'ACTIVE', 'taskDefinition': 'web:1',
            'desiredCount': 1, 'runningCount': 1, 'pendingCount': 0,
            'deployments': [{'status': 'PRIMARY', 'taskDefinition': 'web:1', 'rolloutState': 'COMPLETED'}]}]}))
        return template, current, candidate

    def ingress(self, template, current, candidate, **settings):
        phase = next((p['ParameterValue'] for p in current['Parameters'] if p['ParameterKey'] == 'IngressPhase'), 'alb')
        if phase != 'alb':
            settings.setdefault('SIDECARS', json.dumps([{'name': 'adapter', 'image': ADAPTER}]))
        return self.invoke('release.sh', 'apply-ingress', template, self.sha, DIGEST, ARN,
                           CURRENT=json.dumps({'Stacks': [current]}),
                           CANDIDATE=json.dumps(candidate), **settings)

    def test_ingress_verifies_two_green_revisions_and_keeps_deployed_image(self):
        template, current, candidate = self.ingress_fixture()
        result = self.ingress(template, current, candidate)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual([template, self.sha], [call[1] for call in self.history() if call[0] == 'ci'])
        self.assertIn('execute-change-set', self.history()[-1])

    def test_ingress_accepts_only_a_web_alarm_dependency_without_a_property_change(self):
        template, current, candidate = self.ingress_fixture()
        detail = {'Target': {'Attribute': 'Properties', 'Name': 'Dimensions', 'RequiresRecreation': 'Never'},
                  'Evaluation': 'Dynamic', 'ChangeSource': 'ResourceAttribute', 'CausingEntity': 'WebService.Name'}
        alarm = {'Action': 'Modify', 'LogicalResourceId': 'WebTasksAlarm', 'ResourceType': 'AWS::CloudWatch::Alarm',
                 'PhysicalResourceId': 'leverage-accounts-web-not-running', 'Replacement': 'False',
                 'Scope': ['Properties'], 'Details': [detail]}
        alarm_item = {'Type': 'Resource', 'ResourceChange': alarm}
        candidate['Changes'].append(alarm_item)
        detailed = dict(candidate, Changes=candidate['Changes'][:1])
        result = self.ingress(template, current, candidate, DETAILED=json.dumps(detailed))
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertIn('execute-change-set', self.history()[-1])

        for name, change, proof, web in [
                ('edited alarm', alarm, candidate, True),
                ('missing service evidence', alarm, dict(detailed, Changes=[]), True),
                ('different plan', alarm, dict(detailed, ChangeSetId='other'), True),
                ('other alarm', dict(alarm, PhysicalResourceId='other'), detailed, True),
                ('replacement', dict(alarm, Replacement='True'), detailed, True),
                ('threshold', dict(alarm, Details=[dict(detail, Target=dict(detail['Target'], Name='Threshold'))]),
                 detailed, True),
                ('static edit', dict(alarm, Details=[dict(detail, Evaluation='Static')]), detailed, True),
                ('other dependency', dict(alarm, Details=[dict(detail, CausingEntity='WorkerService.Name')]),
                 detailed, True),
                ('extra edit', dict(alarm, Details=[detail, detail]), detailed, True),
                ('no web change', alarm, detailed, False)]:
            with self.subTest(name=name):
                items = [*candidate['Changes'][:int(web)], dict(alarm_item, ResourceChange=change)]
                result = self.ingress(template, current, dict(candidate, Changes=items), DETAILED=json.dumps(proof))
                self.assertNotEqual(0, result.returncode)
                self.assertNotIn('execute-change-set', str(self.history()))

    def test_ingress_rejects_incomplete_proof_before_execution(self):
        template, current, candidate = self.ingress_fixture()
        for settings in ({'RED_SHA': template}, {'RED_SHA': self.sha}, {'TAG_DIGEST': OTHER},
                         {'DEPLOYED_IMAGE': IMAGE.replace(DIGEST, OTHER)}, {'SERVICES': '{}'},
                         {'TEMPLATE': 'different'}):
            with self.subTest(settings=settings):
                result = self.ingress(template, current, candidate, **settings)
                self.assertNotEqual(0, result.returncode)
                self.assertNotIn('execute-change-set', str(self.history()))

    def test_ingress_requires_awake_network_and_preserves_its_mode(self):
        template, current, candidate = self.ingress_fixture()
        mode = {'ParameterKey': 'YcNetworkMode', 'ParameterValue': 'asleep'}
        current['Parameters'].append(mode)
        candidate['Parameters'].append({'ParameterKey': 'YcNetworkMode', 'UsePreviousValue': True})
        current['Parameters'][1]['ParameterValue'] = '0'
        candidate['Parameters'][1] = {'ParameterKey': 'DesiredCount', 'UsePreviousValue': True}
        self.assertNotEqual(0, self.ingress(template, current, candidate).returncode)
        self.assertNotIn('execute-change-set', str(self.history()))
        mode['ParameterValue'] = 'awake'
        self.assertNotEqual(0, self.ingress(template, current, candidate).returncode)
        self.assertNotIn('execute-change-set', str(self.history()))
        current['Parameters'][1]['ParameterValue'] = '1'
        self.assertEqual(0, self.ingress(template, current, candidate).returncode)

    def test_ingress_refuses_unrelated_parameters_resources_and_phase_jumps(self):
        template, current, candidate = self.ingress_fixture()
        for field, value in [('ImageDigest', OTHER), ('DesiredCount', '0'), ('IngressPhase', 'gateway')]:
            with self.subTest(field=field):
                data = json.loads(json.dumps(candidate))
                next(p for p in data['Parameters'] if p['ParameterKey'] == field)['ParameterValue'] = value
                self.assertNotEqual(0, self.ingress(template, current, data).returncode)
                self.assertNotIn('execute-change-set', str(self.history()))
        for logical, action, replacement in [('WebService', 'Modify', 'Conditional'),
                                             ('WebTask', 'Add', 'False'), ('Alias', 'Modify', 'False'),
                                             ('Edge', 'Remove', 'False'), ('WorkerTask', 'Modify', 'True')]:
            with self.subTest(logical=logical):
                data = json.loads(json.dumps(candidate))
                data['Changes'][0]['ResourceChange'].update(LogicalResourceId=logical, Action=action,
                                                            Replacement=replacement)
                self.assertNotEqual(0, self.ingress(template, current, data).returncode)
                self.assertNotIn('execute-change-set', str(self.history()))

    def test_ingress_phase_changes_including_dns_rollback_and_retirement(self):
        template, current, candidate = self.ingress_fixture()
        for old, new, logical, kind, action, allowed in [
                ('dual', 'gateway', 'Alias', 'AWS::Route53::RecordSet', 'Modify', True),
                ('gateway', 'dual', 'Alias', 'AWS::Route53::RecordSet', 'Modify', True),
                ('gateway', 'detached', 'NoHealthyTargetAlarm', 'AWS::CloudWatch::Alarm', 'Remove', True),
                ('detached', 'gateway', 'NoHealthyTargetAlarm', 'AWS::CloudWatch::Alarm', 'Add', True),
                ('dual', 'gateway', 'NoHealthyTargetAlarm', 'AWS::CloudWatch::Alarm', 'Remove', False),
                ('detached', 'gateway', 'WebService', 'AWS::ECS::Service', 'Modify', True),
                ('detached', 'retired', 'Edge', 'AWS::ElasticLoadBalancingV2::LoadBalancer', 'Remove', True),
                ('gateway', 'detached', 'Edge', 'AWS::ElasticLoadBalancingV2::LoadBalancer', 'Remove', False),
                ('retired', 'detached', 'WebService', 'AWS::ECS::Service', 'Modify', False),
                ('detached', 'retired', 'WorkerTask', 'AWS::ECS::TaskDefinition', 'Remove', False)]:
            with self.subTest(old=old, new=new, logical=logical):
                current['Parameters'] = [*current['Parameters'][:2], {'ParameterKey': 'IngressPhase',
                                                                      'ParameterValue': old}]
                candidate['Parameters'][1] = {'ParameterKey': 'DesiredCount', 'UsePreviousValue': True}
                candidate['Parameters'][2]['ParameterValue'] = new
                change = candidate['Changes'][0]['ResourceChange']
                change.update(LogicalResourceId=logical, ResourceType=kind, Action=action)
                result = self.ingress(template, current, candidate)
                self.assertEqual(allowed, result.returncode == 0, result.stderr)
                self.assertEqual(allowed, 'execute-change-set' in str(self.history()))

    def test_ingress_checks_exact_deployed_containers_for_current_phase(self):
        template, current, candidate = self.ingress_fixture()
        adapter = {'name': 'adapter', 'image': ADAPTER}
        for phase, extras, allowed in [
                ('alb', [adapter], False),
                ('dual', [adapter], True),
                ('dual', [], False),
                ('dual', [dict(adapter, image='nginx:latest')], False),
                ('dual', [dict(adapter, image=ADAPTER.replace(OTHER, DIGEST))], False),
                ('dual', [adapter, adapter], False),
                ('dual', [adapter, dict(adapter, name='other')], False)]:
            with self.subTest(phase=phase, extras=extras):
                current['Parameters'] = [*current['Parameters'][:2], {'ParameterKey': 'IngressPhase',
                                                                      'ParameterValue': phase}]
                candidate['Parameters'][2]['ParameterValue'] = 'dual' if phase == 'alb' else 'gateway'
                result = self.ingress(template, current, candidate, SIDECARS=json.dumps(extras))
                self.assertEqual(allowed, result.returncode == 0, result.stderr)
                self.assertEqual(allowed, 'execute-change-set' in str(self.history()))

    def test_ingress_refuses_to_introduce_an_unpinned_adapter(self):
        template, current, candidate = self.ingress_fixture(adapter_pin='nginx:latest')
        result = self.ingress(template, current, candidate)
        self.assertNotEqual(0, result.returncode)
        self.assertNotIn('execute-change-set', str(self.history()))

    def test_ingress_refuses_live_digest_drift_even_for_valid_image_tag(self):
        template, current, candidate = self.ingress_fixture()
        current['Parameters'][0]['ParameterValue'] = OTHER
        result = self.ingress(template, current, candidate)
        self.assertNotEqual(0, result.returncode)
        self.assertNotIn('execute-change-set', str(self.history()))

    def test_ingress_refuses_a_second_parent_image_even_if_ci_is_green(self):
        template, current, candidate = self.ingress_fixture()
        git = ['git', '-c', 'user.name=Test', '-c', 'user.email=test@example.invalid',
               '-c', 'commit.gpgsign=false']
        tree = subprocess.check_output(['git', 'rev-parse', 'HEAD^{tree}'], cwd=self.root, text=True).strip()
        def commit(*parents):
            return subprocess.check_output([*git, 'commit-tree', tree, *parents, '-m', 'fixture'],
                                           cwd=self.root, text=True).strip()
        side = commit('-p', self.sha)
        merge = commit('-p', template, '-p', side)
        subprocess.run(['git', 'reset', '--soft', merge], cwd=self.root, check=True)
        self.sha = side
        self.env.update(TEMPLATE_SHA=merge, SHA=side, LABEL=side)
        result = self.ingress(merge, current, candidate)
        self.assertNotEqual(0, result.returncode)
        self.assertNotIn('execute-change-set', str(self.history()))
        self.assertIn('first-parent', result.stderr)

    def test_dirty_or_wrong_checkout_refused_before_build(self):
        for sha in ('b' * 40, self.sha[:7]):
            with self.subTest(sha=sha):
                result = self.invoke('release.sh', 'build', sha)
                self.assertNotEqual(0, result.returncode)
                self.assertNotIn('buildx', str(self.history()))

        (self.root / 'accounts/extra').write_text('untracked')
        result = self.invoke('release.sh', 'build', self.sha)
        self.assertNotEqual(0, result.returncode)
        self.assertNotIn('buildx', str(self.history()))

    def test_deployed_read_and_recovery_jobs_can_run_without_new_ci(self):
        for action in ('check', 'close-checkout-requests'):
            with self.subTest(action=action):
                result = self.invoke('run-job.sh', action, GREEN='0')
                self.assertEqual(0, result.returncode, result.stderr)
                self.assertNotIn('register-task-definition', str(self.history()))
                self.assertNotIn(['ci', self.sha], self.history())

    def test_unverified_migration_cannot_run(self):
        for args, settings in (([], {}), ([DIGEST], {}), ([self.sha,DIGEST], {'GREEN':'0'}),
                               ([self.sha,DIGEST], {'TAG_DIGEST':OTHER})):
            with self.subTest(args=args, settings=settings):
                result = self.invoke('run-job.sh', 'migrate', *args, **settings)
                self.assertNotEqual(0, result.returncode)
                self.assertNotIn('register-task-definition', str(self.history()))
                self.assertNotIn('run-task', str(self.history()))

    def test_candidate_migration_uses_the_verified_repository_and_digest(self):
        result = self.invoke('run-job.sh', 'migrate', self.sha, DIGEST,
                             DEPLOYED_IMAGE=IMAGE.replace(DIGEST, OTHER))
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertIn(['ci', self.sha], self.history())
        self.assertIn('run-task', str(self.history()))

    def test_bootstrap_checks_its_deployed_task_image(self):
        for image, accepted in ((IMAGE, True), (IMAGE.replace(DIGEST, OTHER), False)):
            with self.subTest(image=image):
                result = self.invoke('run-job.sh', 'bootstrap', self.sha, DIGEST, BOOTSTRAP='1',
                                     DEPLOYED_IMAGE=image)
                self.assertEqual(accepted, result.returncode == 0, result.stderr)
                self.assertEqual(accepted, 'run-task' in str(self.history()))

    def runs(self):
        return [call[1]['containerOverrides'][0] for call in self.history() if call[0] == 'overrides']

    def deletion(self, n):
        return (f'ACCOUNT_DELETED id={n:08x}-0000-4000-8000-000000000000 '
                f'at=2026-12-07T10:16:00.000000Z mac={n:064x}')

    def test_reapply_deletions_sends_every_logged_deletion_in_batches(self):
        lines = [self.deletion(n) for n in range(400)]
        logged = [line + '\n' for line in lines]
        logged[0] = '[tag] ' + logged[0]
        result = self.invoke('run-job.sh', 'reapply-deletions', '2026-12-07T10:15:00Z', LOGGED=json.dumps(logged))
        self.assertEqual(0, result.returncode, result.stderr)
        query = next(call for call in self.history() if 'filter-log-events' in call)
        self.assertEqual(str((1796638500 - 60) * 1000), query[query.index('--start-time') + 1])
        runs = self.runs()
        self.assertGreater(len(runs), 1)
        sent = []
        for run in runs:
            self.assertEqual(['bin/rails', 'accounts:reapply_deletions'], run['command'])
            env = {item['name']: item['value'] for item in run['environment']}
            self.assertEqual('2026-12-07T10:15:00Z', env['RESTORE_POINT'])
            self.assertLess(len(json.dumps(run).encode()), 8192)
            sent += env['DELETIONS'].split('\n')
        self.assertEqual(lines, sent)

    def test_reapply_deletions_sends_only_lines_in_the_deletion_format(self):
        kept = [self.deletion(1), self.deletion(2)]
        other = [
            self.deletion(3).rsplit(' mac=', 1)[0],
            self.deletion(4) + ' ' + 'x' * 9000,
            'x' * 9000 + ' ' + self.deletion(5),
            'Parameters: ' + self.deletion(6),
            'error\n' + self.deletion(7),
            self.deletion(8) + '\nmore',
            self.deletion(9).replace('mac=', 'mac=A'),
        ]
        result = self.invoke('run-job.sh', 'reapply-deletions', '2026-12-07T10:15:00Z',
                             LOGGED=json.dumps([kept[0], *other, kept[1]]))
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertIn(f'not sent: {len(other)}.', result.stderr)
        runs = self.runs()
        self.assertEqual(1, len(runs))
        env = {item['name']: item['value'] for item in runs[0]['environment']}
        self.assertEqual('\n'.join(kept), env['DELETIONS'])

    def test_reapply_deletions_batch_checks_what_it_is_given(self):
        good = self.deletion(1)
        cases = [
            ('2026-12-07', good),
            ('2026-12-07T10:15:00Z\nx', good),
            ('2026-12-07T10:15:00Z', good + '\nACCOUNT_DELETED id=x'),
            ('2026-12-07T10:15:00Z', '[tag] ' + good),
            ('2026-12-07T10:15:00Z', '\n'.join([good] * 60)),
        ]
        for point, deletions in cases:
            with self.subTest(point=point, deletions=deletions[:80]):
                result = self.invoke('run-job.sh', 'reapply-deletions-batch', RESTORE_POINT=point, DELETIONS=deletions)
                self.assertEqual(2, result.returncode, result.stderr)
                self.assertEqual([], self.runs())
        result = self.invoke('run-job.sh', 'reapply-deletions-batch', RESTORE_POINT='2026-12-07T10:15:00Z',
                             DELETIONS='\n'.join([good] * 30))
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(1, len(self.runs()))

    def test_reapply_deletions_with_nothing_logged_runs_no_task(self):
        result = self.invoke('run-job.sh', 'reapply-deletions', '2026-12-07T10:15:00Z')
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertIn('No account deletion', result.stdout)
        self.assertEqual([], self.runs())

    def test_reapply_deletions_refuses_an_unclear_restore_point(self):
        for point in ('2026-12-07', '2026-12-07T10:15:00+00:00', 'yesterday'):
            with self.subTest(point=point):
                result = self.invoke('run-job.sh', 'reapply-deletions', point)
                self.assertNotEqual(0, result.returncode)
                self.assertNotIn('filter-log-events', str(self.history()))
                self.assertEqual([], self.runs())


if __name__ == '__main__':
    unittest.main()
