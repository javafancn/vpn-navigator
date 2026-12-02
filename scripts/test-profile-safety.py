#!/usr/bin/env python3
"""Run identity and real multi-process repository checks without XCTest.

Usage: python3 scripts/test-profile-safety.py <Swift build Products/Release directory>
The directory must contain VPNNavigatorCore.o and its Swift module.
"""
from pathlib import Path
import subprocess
import sys
import tempfile

products = Path(sys.argv[1]).resolve()
objects = [products / 'VPNNavigatorCore.o'] if (products / 'VPNNavigatorCore.o').is_file() else sorted((products / 'VPNNavigatorCore.build').glob('*.o'))
assert objects, 'Build VPNNavigatorHelper first'
source = Path(__file__).resolve().parent / 'local-tests' / 'ProfileSafetyRegression.swift'
certificate = source.parents[1].parent / 'Sources' / 'VPNNavigatorCoreTests' / 'HealthCertificateFixture.swift'
with tempfile.TemporaryDirectory(prefix='vpnnav-profile-checks-') as work:
    folder = Path(work)
    binary = folder / 'profile-checks'
    subprocess.run(['openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes',
                    '-subj', '/CN=VPN Navigator synthetic material fixture', '-days', '1',
                    '-keyout', str(folder / 'key.pem'), '-out', str(folder / 'cert.pem')],
                   check=True, capture_output=True, timeout=20)
    aes, rc2 = 'AES-256-CBC', 'PBE-SHA1-RC2-40'
    help_result = subprocess.run(['openssl', 'pkcs12', '-help'], text=True, capture_output=True, timeout=10)
    legacy = ['-legacy'] if any(line.split()[:1] == ['-legacy']
                               for line in (help_result.stdout + help_result.stderr).splitlines()) else []
    for name, key_pbe, cert_pbe in [('bundle.p12', aes, aes), ('legacy-cert.p12', aes, rc2), ('legacy-key.p12', rc2, aes)]:
        subprocess.run(['openssl', 'pkcs12', '-export', *(legacy if rc2 in (key_pbe, cert_pbe) else []),
                        '-inkey', str(folder / 'key.pem'), '-in', str(folder / 'cert.pem'),
                        '-out', str(folder / name), '-passout', 'pass:fixture', '-keypbe', key_pbe, '-certpbe', cert_pbe],
                       check=True, timeout=20)
    subprocess.run(['openssl', 'pkcs8', '-topk8', '-in', str(folder / 'key.pem'),
                    '-out', str(folder / 'encrypted.pem'), '-passout', 'pass:fixture'],
                   check=True, timeout=20)
    subprocess.run(['swiftc', '-O', '-parse-as-library', '-module-cache-path', str(folder / 'modules'),
                    '-I', str(products), '-I', str(products / 'Modules'),
                    *map(str, objects), str(source), str(certificate), '-o', str(binary)],
                   check=True, timeout=90)
    subprocess.run([str(binary), str(folder)], check=True, timeout=120)
