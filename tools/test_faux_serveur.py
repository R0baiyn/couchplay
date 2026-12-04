"""Vérifie les modes du faux serveur : python -I tools/test_faux_serveur.py"""

import base64
import calendar
import gzip
import http.client
import importlib.util
import json
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from datetime import datetime
from pathlib import Path
from urllib.parse import urlsplit
from xml.etree import ElementTree

ICI = Path(__file__).resolve().parent
FIXTURES = ICI.parent / 'test' / 'fixtures'
spec = importlib.util.spec_from_file_location('faux', ICI / 'faux-serveur.py')
faux = importlib.util.module_from_spec(spec)
spec.loader.exec_module(faux)


def get(port, chemin, entetes={}):
    connexion = http.client.HTTPConnection('localhost', port, timeout=10)
    connexion.request('GET', chemin, headers=entetes)
    reponse = connexion.getresponse()
    return reponse, connexion


def api(port, utilisateur, action=''):
    reponse, connexion = get(
        port, f'/player_api.php?username={utilisateur}&password=x{action}'  # pre-push:allow : fictif
    )
    corps = reponse.read()
    connexion.close()
    return reponse, corps


def attendre(condition, message):
    """Attend un effet du côté serveur (autre fil), 5 s au plus."""
    limite = time.monotonic() + 5
    while not condition():
        assert time.monotonic() < limite, message
        time.sleep(0.05)


def direct_listes(port):
    _, corps = api(port, 'demo', '&action=get_live_categories')
    categories = {c['category_id']: c['category_name'] for c in json.loads(corps)}
    assert categories['104'] == 'FRANCE HD' and '1346' not in categories
    _, corps = api(port, 'demo', '&action=get_live_streams')
    chaines = json.loads(corps)
    # Les types relevés sur le vrai serveur sont gardés.
    assert {c['stream_type'] for c in chaines} == {'live', 'radio_streams'}
    assert {type(c['tv_archive_duration']) for c in chaines} == {int, str}
    assert any(c['epg_channel_id'] is None for c in chaines)
    assert any(c['stream_icon'] == '' for c in chaines)
    _, corps = api(port, 'demo', '&action=get_live_streams&category_id=105')
    assert {c['category_id'] for c in json.loads(corps)} == {'105'}

    faux.charger(FIXTURES, 1)
    _, corps = api(port, 'demo', '&action=get_live_streams')
    ids = [c['category_id'] for c in json.loads(corps)]
    assert len(ids) == len(set(ids)), '--max-par-categorie vaut pour les chaînes'
    faux.charger(FIXTURES)


def lire_guide(port, utilisateur):
    r, c = get(port, f'/xmltv.php?username={utilisateur}&password=x')  # pre-push:allow : fictif
    corps = r.read()
    c.close()
    assert r.status == 200 and r.getheader('Content-Encoding') == 'gzip'
    texte = gzip.decompress(corps).decode('utf-8')
    assert '<!DOCTYPE tv SYSTEM "xmltv.dtd">' in texte
    return texte, ElementTree.fromstring(texte.encode('utf-8'))


def instant(date):
    assert re.fullmatch(r'\d{14} \+0100', date), date
    return datetime.strptime(date, '%Y%m%d%H%M%S %z').timestamp()


def direct_guide(port):
    texte, racine = lire_guide(port, 'demo')
    annoncees = [c.get('id') for c in racine.findall('channel')]
    assert len(annoncees) == len(set(annoncees)), 'une seule fois par id'
    assert {'chaine1.test', 'sansprogramme.test', '12345'} <= set(annoncees)
    assert 'absente.test' not in annoncees
    programmes = racine.findall('programme')
    assert {p.get('channel') for p in programmes} == set(annoncees) - {
        'sansprogramme.test'
    }
    maintenant = time.time()
    suite = [
        (instant(p.get('start')), instant(p.get('stop')))
        for p in programmes
        if p.get('channel') == 'chaine1.test'
    ]
    assert any(d <= maintenant < f for d, f in suite), 'un programme en cours'
    assert all(30 * 60 <= f - d <= 90 * 60 for d, f in suite)
    assert all(a[1] == b[0] for a, b in zip(suite, suite[1:])), 'sans trou'
    assert suite[0][0] <= maintenant - 3 * 3600
    assert suite[-1][1] >= maintenant + 3 * 86400
    for entite in ('&amp;', '&apos;', '&quot;'):
        assert entite in texte, entite
    assert any('é' in p.findtext('title') for p in programmes)
    assert any(p.find('desc') is None for p in programmes)
    assert any(p.find('desc') is not None for p in programmes)


def direct_sans_guide(port):
    _, racine = lire_guide(port, 'sansguide')
    assert list(racine) == []
    _, corps = api(port, 'sansguide', '&action=get_live_streams')
    assert json.loads(corps), 'les chaînes restent servies'


def direct_flux(port, mire):
    r, c = get(port, '/live/demo/x/9001.ts')  # pre-push:allow : fictif
    assert r.status == 200 and r.getheader('Content-Length') is None
    assert r.getheader('Content-Type') == 'video/mp2t'
    contenu = mire.read_bytes()
    assert r.read(3 * len(contenu)) == contenu * 3, 'la mire tourne en boucle'
    r.close()
    c.close()
    attendre(lambda: faux.flux_ouverts['demo'] == 0, 'fil du direct libéré')

    # Au débit demandé, passé les secondes envoyées d'avance.
    faux.Requete.debit_direct = 64
    r, c = get(port, '/live/demo/x/9001.ts')  # pre-push:allow : fictif
    debut = time.monotonic()  # Après la connexion, qui peut prendre 2 s.
    octets = 64 * 1024 * (faux.AVANCE_DIRECT + 1)
    assert len(r.read(octets)) == octets
    assert time.monotonic() - debut >= 0.4, '1 s de direct de plus que l avance'
    r.close()
    c.close()


def direct_coupe(port):
    assert faux.Requete.duree_coupe == 15
    faux.Requete.duree_coupe = 1
    faux.Requete.debit_direct = 256
    r, c = get(port, '/live/coupe/x/9001.ts')  # pre-push:allow : fictif
    debut = time.monotonic()
    r.read()  # Se termine : le serveur ferme.
    assert 0.8 <= time.monotonic() - debut < 5
    c.close()
    faux.Requete.duree_coupe = 15


def direct_plein(port):
    faux.Requete.debit_direct = 256
    premier, c1 = get(port, '/live/plein/x/9001.ts')  # pre-push:allow : fictif
    assert premier.status == 200
    second, c2 = get(port, '/live/plein/x/9002.ts')  # pre-push:allow : fictif
    assert second.status == 403
    premier.close()
    c1.close()
    c2.close()
    attendre(lambda: faux.flux_ouverts['plein'] == 0, 'compteur de plein rendu')


def direct_deuxieme_connexion(port):
    assert faux.Requete.delai_coupure == 14
    faux.Requete.delai_coupure = 1
    faux.Requete.debit_direct = 256
    ancien, c1 = get(port, '/live/zap/x/9001.ts')  # pre-push:allow : fictif
    recent, c2 = get(port, '/live/zap/x/9002.ts')  # pre-push:allow : fictif
    debut = time.monotonic()
    assert recent.status == 200, 'la 2e connexion est acceptée'
    ancien.read()
    assert 0.8 <= time.monotonic() - debut < 5, 'l ancienne coupée après le délai'
    assert len(recent.read(700_000)) == 700_000, 'la nouvelle continue'
    recent.close()
    c1.close()
    c2.close()
    faux.Requete.delai_coupure = 14


def direct_raccord(port, dossier):
    """D'une boucle à l'autre, les horodatages doivent continuer."""
    ffmpeg, ffprobe = shutil.which('ffmpeg'), shutil.which('ffprobe')
    if not ffmpeg or not ffprobe:
        print('ffmpeg absent : raccord de boucle non vérifié')
        return
    mire = Path(dossier) / 'court.ts'
    subprocess.run(
        [ffmpeg, '-v', 'error', '-f', 'lavfi', '-i', 'testsrc=size=160x120',
         '-t', '2', '-c:v', 'mpeg2video', '-f', 'mpegts', str(mire)],
        check=True,
    )
    faux.Requete.direct = mire
    faux.Requete.debit_direct = 100_000
    r, c = get(port, '/live/demo/x/9001.ts')  # pre-push:allow : fictif
    recu = r.read(3 * mire.stat().st_size)
    r.close()
    c.close()
    sortie = subprocess.run(
        [ffprobe, '-v', 'error', '-show_entries', 'packet=dts_time',
         '-of', 'default=nk=1:nw=1', '-'],
        input=recu, capture_output=True, check=True,
    ).stdout
    dts = [float(d) for d in sortie.split()]
    assert dts[-1] - dts[0] > 4, 'au moins deux boucles'
    assert all(a < b for a, b in zip(dts, dts[1:])), 'horodatages continus'


def heure_paris():
    for date, decalage in (
        ('2026-01-15 12:00', 3600),
        ('2026-07-15 12:00', 7200),
        ('2026-03-29 00:59', 3600),
        ('2026-03-29 01:00', 7200),
        ('2026-10-25 00:59', 7200),
        ('2026-10-25 01:00', 3600),
    ):
        t = calendar.timegm(time.strptime(date, '%Y-%m-%d %H:%M'))
        assert faux.decalage_paris(t) == decalage, date


def en_paris(instant, forme='%Y-%m-%d %H:%M:%S'):
    local = instant + faux.decalage_paris(instant)
    return time.strftime(forme, time.gmtime(local))


def adresse_replay(ident, debut, minutes, utilisateur='demo'):
    date = en_paris(debut, '%Y-%m-%d:%H-%M')
    return f'/timeshift/{utilisateur}/x/{minutes}/{date}/{ident}.ts'


def code(port, chemin, entetes={}):
    r, c = get(port, chemin, entetes)
    r.close()
    c.close()
    return r.status


def redirection(port, chemin, entetes={}):
    r, c = get(port, chemin, entetes)
    r.read()
    c.close()
    assert r.status == 302, (r.status, chemin)
    assert r.getheader('Content-Type').startswith('text/html')
    cible = urlsplit(r.getheader('Location'))
    assert re.fullmatch(r'/t/v2\.1\.[0-9a-f-]+/\d+\.ts', cible.path), cible.path
    return cible


def ouvrir(cible, entetes={}):
    """Suit la redirection, vers l'hôte qu'elle désigne."""
    connexion = http.client.HTTPConnection(cible.netloc, timeout=10)
    connexion.request('GET', cible.path, headers=entetes)
    return connexion.getresponse(), connexion


def replay_flux(port, mire):
    faux.Requete.direct = mire
    faux.Requete.debit_direct = 4
    une_heure = int(time.time()) - 3600
    chemin = adresse_replay(9001, une_heure, 2)
    cible = redirection(port, chemin)
    assert cible.netloc == f'127.0.0.1:{port}', 'un autre hôte, même port'
    assert redirection(port, chemin, {'Range': 'bytes=0-9'}).path == cible.path
    # Hôte gardé sauf localhost / 127.0.0.1 ; le port reçu est repris tel quel
    # (adb reverse : il diffère du port d'écoute).
    for hote, attendu in (('127.0.0.1:18095', 'localhost:18095'),
                          ('10.0.2.2:18080', '10.0.2.2:18080')):
        assert redirection(port, chemin, {'Host': hote}).netloc == attendu
    assert redirection(port, chemin.replace(':', '%3A')).path == cible.path

    taille = 120 * 4 * 1024 // 188 * 188
    contenu = mire.read_bytes()
    attendu = (contenu * (taille // len(contenu) + 1))[:taille]
    assert taille > len(contenu), 'la mire doit boucler dans ce cas'
    r, c = ouvrir(cible)
    assert r.status == 200 and r.getheader('Content-Type') == 'video/mp2t'
    assert r.getheader('Content-Length') == str(taille), 'durée demandée'
    assert r.getheader('Accept-Ranges') == 'bytes'
    assert r.read() == attendu
    c.close()
    debut = len(contenu) - 10
    r, c = ouvrir(cible, {'Range': f'bytes={debut}-{debut + 19}'})
    assert r.status == 206 and r.read() == attendu[debut : debut + 20]
    plage = f'bytes {debut}-{debut + 19}/{taille}'
    assert r.getheader('Content-Range') == plage
    c.close()

    # Programme en cours : coupé à maintenant (début tronqué à la minute).
    cible = redirection(port, adresse_replay(9001, time.time() - 300, 60))
    r, c = ouvrir(cible)
    secondes = int(r.getheader('Content-Length')) / (4 * 1024)
    assert 299 <= secondes <= 362, secondes
    r.close()
    c.close()


def replay_refus(port):
    maintenant = int(time.time())
    for chemin, attendu in (
        (adresse_replay(9001, maintenant + 600, 10), 404),
        (adresse_replay(9001, maintenant - 11 * 86400, 10), 404),
        (adresse_replay(9002, maintenant - 4 * 86400, 10), 404),
        (adresse_replay(9003, maintenant - 3600, 10), 404),
        (adresse_replay(1, maintenant - 3600, 10), 404),
        (adresse_replay(9001, maintenant - 3600, 10, 'sansarchive'), 404),
        (adresse_replay(9001, maintenant - 3600, 10, '429'), 429),
        (adresse_replay(9001, maintenant - 3600, 0), 400),
        (adresse_replay(9001, maintenant - 3600, 'dix'), 400),
        ('/timeshift/demo/x/10/hier/9001.ts', 400),
        ('/timeshift/demo/x/10/0001-01-01:00-00/9001.ts', 400),
        ('/timeshift/demo/x', 400),
        ('/t/v2.1.abc/9001.ts', 400),
    ):
        assert code(port, chemin) == attendu, chemin


def replay_connexions(port):
    """Un compte, une lecture : la plus récente reste, replay ou direct."""
    faux.Requete.delai_coupure = 1
    faux.Requete.debit_direct = 256
    hier = time.time() - 86400
    direct, c1 = get(port, '/live/duo/x/9001.ts')  # pre-push:allow : fictif
    cible = redirection(port, adresse_replay(9001, hier, 30, 'duo'))
    replay, c2 = ouvrir(cible)
    debut = time.monotonic()
    direct.read()
    assert 0.8 <= time.monotonic() - debut < 5, 'le replay coupe le direct'
    c1.close()
    suivant, c3 = get(port, '/live/duo/x/9002.ts')  # pre-push:allow : fictif
    time.sleep(1.5)
    try:
        replay.read()
        raise AssertionError('le direct doit couper le replay')
    except http.client.IncompleteRead:
        pass
    suivant.close()
    c2.close()
    c3.close()
    attendre(lambda: faux.flux_ouverts['duo'] == 0, 'fils libérés')
    faux.Requete.delai_coupure = 14

    cible = redirection(port, adresse_replay(9001, hier, 30, 'plein'))
    premier, c1 = ouvrir(cible)
    second, c2 = ouvrir(cible)
    assert (premier.status, second.status) == (200, 403)
    premier.close()
    c1.close()
    c2.close()
    attendre(lambda: faux.flux_ouverts['plein'] == 0, 'compteur de plein rendu')


def grille(port, ident, utilisateur='demo'):
    action = f'&action=get_simple_data_table&stream_id={ident}'
    _, corps = api(port, utilisateur, action)
    return json.loads(corps)['epg_listings']


def replay_grille(port):
    maintenant = int(time.time())
    xml = lire_guide(port, 'demo')[1].findall('programme')
    for ident, jours, epg in (
        (9001, 10, 'chaine1.test'),
        (9002, 3, 'chaine2.test'),
        (9011, 2, 'sport1.test'),
    ):
        entrees = grille(port, ident)
        limite = maintenant - jours * 86400
        assert limite - 5 <= entrees[0]['start_timestamp'] < limite + 5400
        assert entrees[-1]['stop_timestamp'] >= maintenant + 86400
        assert entrees[-1]['start_timestamp'] < maintenant + 86400 + 5
        assert all(a['stop_timestamp'] == b['start_timestamp']
                   for a, b in zip(entrees, entrees[1:])), 'sans trou'
        for e in entrees:
            assert e['channel_id'] == epg and isinstance(e['id'], str)
            for champ in ('start_timestamp', 'stop_timestamp', 'has_archive',
                          'now_playing'):
                assert type(e[champ]) is int, champ
            assert e['start'] == en_paris(e['start_timestamp'])
            assert e['end'] == en_paris(e['stop_timestamp'])
            fini = e['stop_timestamp'] <= maintenant
            en_cours = e['start_timestamp'] <= maintenant < e['stop_timestamp']
            assert e['has_archive'] == int(fini), e
            assert e['now_playing'] == int(en_cours), e
        assert sum(e['now_playing'] for e in entrees) == 1
        # Mêmes programmes que le guide XML, là où ils se recouvrent.
        du_xml = {instant(p.get('start')): p.findtext('title')
                  for p in xml if p.get('channel') == epg}
        communs = [e for e in entrees if e['start_timestamp'] in du_xml]
        assert len(communs) > 20, len(communs)
        assert all(base64.b64decode(e['title']).decode() ==
                   du_xml[e['start_timestamp']] for e in communs)
        assert min(du_xml) <= maintenant - 25 * 3600, 'passé du guide'
        # Le début d'un programme passé s'ouvre.
        depart = entrees[1]['start_timestamp']
        assert redirection(port, adresse_replay(ident, depart, 5))
    assert min(instant(p.get('start')) for p in xml
               if p.get('channel') == 'chaine8.test') > maintenant - 6 * 3600
    sans = grille(port, 9008)
    assert sans and not any(e['has_archive'] for e in sans)
    assert sans[0]['stop_timestamp'] > maintenant - 5, 'pas de passé'
    for ident in (9003, 9004, 9005, 1, 'x'):
        assert grille(port, ident) == [], ident

    _, corps = api(port, 'demo')
    serveur = json.loads(corps)['server_info']
    assert serveur['time_now'] == en_paris(serveur['timestamp_now'])


def replay_sans_archive(port):
    _, corps = api(port, 'sansarchive', '&action=get_live_streams')
    chaines = json.loads(corps)
    assert chaines and all(
        (c['tv_archive'], c['tv_archive_duration']) == (0, 0) for c in chaines
    )
    assert not any(e['has_archive'] for e in grille(port, 9001, 'sansarchive'))
    maintenant = time.time()
    xml = lire_guide(port, 'sansarchive')[1].findall('programme')
    assert min(instant(p.get('start')) for p in xml) > maintenant - 6 * 3600
    _, corps = api(port, 'demo', '&action=get_live_streams')
    intactes = json.loads(corps)
    assert any(c['tv_archive'] == 1 for c in intactes), 'listes intactes'


def replay_raccord(port, dossier):
    """Un replay plus long que la mire : horodatages continus, Range exact."""
    ffprobe = shutil.which('ffprobe')
    mire = Path(dossier) / 'court.ts'
    if not ffprobe or not mire.is_file():
        print('ffmpeg absent : raccords du replay non vérifiés')
        return
    taille_mire = mire.stat().st_size
    faux.Requete.direct = mire
    faux.Requete.debit_direct = 4 * taille_mire // (60 * 1024) + 1
    cible = redirection(port, adresse_replay(9001, time.time() - 3600, 1))
    r, c = ouvrir(cible)
    corps = r.read()
    c.close()
    assert len(corps) > 3.5 * taille_mire
    sortie = subprocess.run(
        [ffprobe, '-v', 'error', '-select_streams', 'v', '-show_entries',
         'packet=dts_time', '-of', 'default=nk=1:nw=1', '-'],
        input=corps, capture_output=True, check=True,
    ).stdout
    dts = [float(d) for d in sortie.split()]
    assert all(a < b for a, b in zip(dts, dts[1:])), 'horodatages continus'
    assert dts[-1] - dts[0] > 6, 'plus de trois tours de 2 s'
    # Une reprise au milieu d'un paquet d'un tour suivant rend les mêmes octets.
    debut = 2 * taille_mire + 1000
    r, c = ouvrir(cible, {'Range': f'bytes={debut}-{debut + 99_999}'})
    assert r.status == 206 and r.read() == corps[debut : debut + 100_000]
    c.close()


def arret_fin_entree():
    """Un banc tué sans arrêter son serveur ne laisse pas le port pris."""
    commande = [sys.executable, '-I', '-u', str(ICI / 'faux-serveur.py'),
                '--port', '0', '--donnees', str(FIXTURES),
                '--arret-fin-entree']
    with subprocess.Popen(
        commande, stdin=subprocess.PIPE, stdout=subprocess.PIPE
    ) as serveur:
        try:
            ecoute = any(b'http://localhost:' in ligne
                         for ligne in serveur.stdout)
            assert ecoute and serveur.poll() is None, 'doit écouter'
            serveur.stdin.close()
            assert serveur.wait(timeout=10) == 0, 'doit s’arrêter'
        finally:
            serveur.kill()


def principal():
    entrees = [{'category_id': c, 'n': i} for i, c in enumerate('aabaab')]
    assert faux.premiers_par_categorie(entrees, 2) == [
        entrees[0], entrees[1], entrees[2], entrees[5]
    ]
    assert faux.premiers_par_categorie(entrees, 0) == []

    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as dossier:
        # Assez gros pour qu'un flux non lu reste ouvert côté serveur.
        video = Path(dossier) / 'mire.mkv'
        video.write_bytes(bytes(range(256)) * 80_000)
        mire = Path(dossier) / 'mire.ts'
        mire.write_bytes(bytes(range(251)) * 400)
        faux.charger(FIXTURES)
        faux.Requete.video = video
        faux.Requete.video_hd = video
        faux.Requete.direct = mire
        faux.Requete.debit_direct = 100_000
        serveur = faux.ThreadingHTTPServer(('localhost', 0), faux.Requete)
        threading.Thread(target=serveur.serve_forever, daemon=True).start()
        port = serveur.server_address[1]

        r, corps = api(port, 'demo')
        infos = json.loads(corps)['user_info']
        assert (infos['auth'], infos['status']) == (1, 'Active'), infos
        r, corps = api(port, 'refuse', '&action=get_vod_streams')
        assert json.loads(corps)['user_info']['auth'] == 0
        r, corps = api(port, 'expire')
        assert json.loads(corps)['user_info']['status'] == 'Expired'
        r, _ = api(port, '429')
        assert r.status == 429
        r, corps = api(port, 'html', '&action=get_vod_streams')
        assert r.status == 200 and corps.startswith(b'<html>')

        r, corps = api(port, 'demo', '&action=get_vod_streams')
        assert isinstance(json.loads(corps), list)
        r, corps = api(port, 'demo', '&action=get_vod_info&vod_id=../account')
        assert 'movie_data' in json.loads(corps), 'id hors chiffres refusé'
        r, corps = api(port, 'demo', '&action=get_action_inconnue')
        assert corps == b'[]'

        heure_paris()
        # Avant direct_raccord, qui change la mire.
        replay_flux(port, mire)
        replay_refus(port)
        replay_connexions(port)
        replay_grille(port)
        replay_sans_archive(port)
        faux.Requete.debit_direct = 100_000
        direct_listes(port)
        direct_guide(port)
        direct_sans_guide(port)
        direct_flux(port, mire)
        direct_coupe(port)
        direct_plein(port)
        direct_deuxieme_connexion(port)
        direct_raccord(port, dossier)
        replay_raccord(port, dossier)

        entetes = {'Range': 'bytes=10-19'}
        r, c = get(port, '/movie/demo/x/1.mkv', entetes)  # pre-push:allow : fictif
        assert r.status == 206 and r.read() == bytes(range(10, 20))
        assert r.getheader('Content-Range') == f'bytes 10-19/{video.stat().st_size}'
        c.close()

        taille = video.stat().st_size
        r, c = get(port, '/movie/coupe/x/1.mkv')  # pre-push:allow : fictif
        assert r.status == 200 and r.getheader('Content-Length') == str(taille)
        try:
            r.read()
            raise AssertionError('le flux sans Range doit être coupé')
        except http.client.IncompleteRead as e:
            recu = e.partial
        c.close()
        assert recu == video.read_bytes()[: taille // 2], len(recu)
        r, c = get(port, '/movie/coupe/x/1.mkv',  # pre-push:allow : fictif
                   {'Range': f'bytes={len(recu)}-'})
        assert r.status == 206
        assert recu + r.read() == video.read_bytes(), 'la reprise aboutit'
        c.close()

        faux.Requete.debit = 50
        debut = time.monotonic()
        r, c = get(port, '/movie/demo/x/1.mkv',  # pre-push:allow : fictif
                   {'Range': 'bytes=0-25599'})
        assert len(r.read()) == 25600
        assert time.monotonic() - debut >= 0.45, '25 Kio à 50 Kio/s'
        c.close()
        faux.Requete.debit = None

        premier, c1 = get(port, '/series/plein/x/1.mkv')  # pre-push:allow : fictif
        assert premier.status == 200
        second, c2 = get(port, '/series/plein/x/2.mkv')  # pre-push:allow : fictif
        assert second.status == 403, 'un 2e flux simultané est refusé'
        c1.close()
        c2.close()
        # Le fil du 1er flux peut tenir la vidéo ouverte encore un instant.
        serveur.shutdown()
    arret_fin_entree()
    print('Faux serveur : tout est bon')


if __name__ == '__main__':
    principal()
