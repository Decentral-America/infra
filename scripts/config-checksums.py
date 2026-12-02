#!/usr/bin/env python3
"""Keep each node StatefulSet's pod-template `checksum/config` annotation equal to the sha256 of the
ConfigMap it mounts (clusters/<network>/apps/nodes.yaml).

Why: the nodes read dcc.conf only at startup, and a ConfigMap change alone does not restart StatefulSet
pods. Config-only changes were applied by Flux but never reached the running nodes (found 2026-10-10
while rotating the REST API key hashes; pods kept the old config until a manual rollout restart). A
changed annotation changes the pod template, so Kubernetes rolls the pod.

  config-checksums.py --check   exit 1 if any annotation is missing or stale (CI)
  config-checksums.py --fix     rewrite the annotations in place (render-networks.py applies the same)
"""
import glob, hashlib, json, re, sys
import yaml

PATHS = 'clusters/*/apps/nodes.yaml'
KEY = 'checksum/config'


def expected(docs):
    cms = {d['metadata']['name']: d.get('data', {}) for d in docs if d['kind'] == 'ConfigMap'}
    out = {}
    for d in docs:
        if d['kind'] != 'StatefulSet':
            continue
        t = d['spec']['template']
        mounted = [v['configMap']['name'] for v in t['spec'].get('volumes', []) if 'configMap' in v]
        blob = json.dumps({m: cms[m] for m in sorted(mounted)}, sort_keys=True).encode()
        out[d['metadata']['name']] = (hashlib.sha256(blob).hexdigest(), t['metadata'].get('annotations', {}).get(KEY))
    return out


def stale_annotations(text):
    exp = expected([d for d in yaml.safe_load_all(text) if d])
    return exp, {n: want for n, (want, have) in exp.items() if want != have}


def annotate(text):
    """Return text with every StatefulSet's annotation set (comments preserved)."""
    for name, want in stale_annotations(text)[1].items():
        pat = re.compile(r'(  template:\n    metadata:\n)((?:      annotations:\n(?:        .*\n)*?)?)(      labels:\n        app: ' + re.escape(name) + r'\n)')
        m = pat.search(text)
        if not m:
            sys.exit(f'cannot locate the pod template of {name}')
        ann = m.group(2)
        if ann:
            ann_lines = [l for l in ann.splitlines(keepends=True)[1:] if not l.strip().startswith(KEY + ':')]
            ann = '      annotations:\n' + ''.join(ann_lines) + f'        {KEY}: "{want}"\n'
        else:
            ann = f'      annotations:\n        {KEY}: "{want}"\n'
        text = text[:m.start()] + m.group(1) + ann + m.group(3) + text[m.end():]
    return text


def main(mode):
    paths = sorted(glob.glob(PATHS))
    if not paths:
        sys.exit(f'no file matches {PATHS}')
    failed = False
    for path in paths:
        text = open(path).read()
        exp, stale = stale_annotations(text)
        if mode == '--check':
            for n, (want, have) in exp.items():
                print(f"{'OK   ' if want == have else 'STALE'} {path} {n}: annotation={have} expected={want}")
            if stale:
                failed = True
                print(f'::error::{path}: stale {KEY} annotation(s); run scripts/render-networks.py --write and commit')
        else:
            open(path, 'w').write(annotate(text))
            print(f'{path}: annotations written:', ', '.join(exp))
    return 1 if failed else 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1] if len(sys.argv) > 1 else '--check'))
