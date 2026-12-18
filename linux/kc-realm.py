# Realm for the Keycloak cluster (rendered by deploy.sh, runs on the primary
# node with python3 -, talks to the local node over HTTP 8080).
# Realm -> LDAP federation to AD over LDAPS (both DCs, username = UPN) ->
# TOTP as a default required action -> full sync -> at least one user.
# parentId of the LDAP component MUST be the realm UUID, not its name: with the
# name the component is orphaned and sync reports "0 imported" forever.
# Placeholders: __KC_REALM__ __LDAP_URLS__ __BIND_UPN__ __BASE_DN__ __LAB_PW__
import json
import sys
import urllib.error
import urllib.parse
import urllib.request

BASE = 'http://127.0.0.1:8080'
REALM = '__KC_REALM__'


def call(method, path, token=None, body=None, form=None):
    headers = {}
    data = None
    if token:
        headers['Authorization'] = 'Bearer ' + token
    if body is not None:
        data = json.dumps(body).encode()
        headers['Content-Type'] = 'application/json'
    if form is not None:
        data = urllib.parse.urlencode(form).encode()
        headers['Content-Type'] = 'application/x-www-form-urlencoded'
    req = urllib.request.Request(BASE + path, data=data, headers=headers, method=method)
    with urllib.request.urlopen(req, timeout=120) as r:
        raw = r.read()
        return json.loads(raw) if raw else None


tok = call('POST', '/realms/master/protocol/openid-connect/token', form={
    'grant_type': 'password', 'client_id': 'admin-cli',
    'username': 'admin', 'password': '__LAB_PW__'})['access_token']

try:
    call('GET', '/admin/realms/' + REALM, tok)
except urllib.error.HTTPError as e:
    if e.code != 404:
        raise
    call('POST', '/admin/realms', tok, {'realm': REALM, 'enabled': True})
    print('realm created')
realm_id = call('GET', '/admin/realms/' + REALM, tok)['id']

comps = call('GET', '/admin/realms/%s/components?type=org.keycloak.storage.UserStorageProvider' % REALM, tok)
ldap = [c for c in comps if c['name'] == 'ad-ldap']
if not ldap:
    cfg = {
        'enabled': ['true'], 'vendor': ['ad'], 'editMode': ['READ_ONLY'],
        'connectionUrl': ['__LDAP_URLS__'], 'useTruststoreSpi': ['always'],
        'authType': ['simple'], 'bindDn': ['__BIND_UPN__'], 'bindCredential': ['__LAB_PW__'],
        'usersDn': ['__BASE_DN__'], 'searchScope': ['2'],
        'usernameLDAPAttribute': ['userPrincipalName'], 'rdnLDAPAttribute': ['cn'],
        'uuidLDAPAttribute': ['objectGUID'],
        'userObjectClasses': ['person, organizationalPerson, user'],
        'customUserSearchFilter': ['(userPrincipalName=*)'],
        'importEnabled': ['true'], 'syncRegistrations': ['false'], 'pagination': ['true'],
        'trustEmail': ['true'],
    }
    call('POST', '/admin/realms/%s/components' % REALM, tok, {
        'name': 'ad-ldap', 'providerId': 'ldap',
        'providerType': 'org.keycloak.storage.UserStorageProvider',
        'parentId': realm_id, 'config': cfg})
    comps = call('GET', '/admin/realms/%s/components?type=org.keycloak.storage.UserStorageProvider' % REALM, tok)
    ldap = [c for c in comps if c['name'] == 'ad-ldap']
ldap = ldap[0]
print('ldap provider', ldap['id'], 'parent', ldap['parentId'])

ra = call('GET', '/admin/realms/%s/authentication/required-actions/CONFIGURE_TOTP' % REALM, tok)
ra['enabled'] = True
ra['defaultAction'] = True
call('PUT', '/admin/realms/%s/authentication/required-actions/CONFIGURE_TOTP' % REALM, tok, ra)

sync = call('POST', '/admin/realms/%s/user-storage/%s/sync?action=triggerFullSync' % (REALM, ldap['id']), tok)
print('sync', sync)
count = call('GET', '/admin/realms/%s/users/count' % REALM, tok)
print('users in realm', count)
sys.exit(0 if int(count) > 0 else 1)
