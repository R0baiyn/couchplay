"""Faux serveur de catalogue, pour essayer l'app sans solliciter le vrai.

Lancement : python -I tools/faux-serveur.py [--port 8080] [--donnees DIR]
            [--video FICHIER] [--video-hd FICHIER] [--max-par-categorie N]
            [--debit KIO_PAR_S] [--direct FICHIER] [--debit-direct KIO_PAR_S]
            [--delai-coupure S] [--arret-fin-entree]

Dans l'app : hôte http://localhost:8080 (PC) ou http://<IP du PC>:8080
(téléphone), mot de passe quelconque. Le nom d'utilisateur choisit le
comportement :
  refuse   identifiants refusés (auth 0)
  expire   abonnement expiré
  lent     chaque réponse attend 5 s
  muet     chaque réponse attend 40 s, plus que le délai de l'app
  html     page HTML à la place du JSON (pare-feu, page d'erreur)
  plein    max_connections 1 appliqué : un 2e flux simultané reçoit un 403
  coupe    un film ou épisode demandé sans Range est coupé au milieu du
           fichier ; une requête avec Range (reprise) aboutit ; un replay
           aussi. Un flux du direct est coupé au bout de 15 s
  sansguide  guide des programmes vide
  sansarchive  aucune chaîne n'a de replay (tv_archive 0)
  403, 429, 500…  ce code HTTP à chaque requête
  autre    fonctionnement normal

Le catalogue vient de probe/ (vraies réponses enregistrées, hors git) ou, à
défaut, de test/fixtures/. Les listes respectent category_id, comme le vrai
serveur. Les films dont le nom porte SD ou HD jouent la vidéo --video-hd
(probe/mire-720p.mkv par défaut), les autres films et tous les épisodes la
vidéo --video : la résolution affichée par le lecteur montre quelle version
est lue. --debit bride l'envoi des vidéos (Kio/s), pour voir avancer un
téléchargement.

Direct : /live/U/P/<id>.ts envoie la mire --direct (probe/mire-720p.ts par
défaut) en boucle (par ffmpeg s'il est là, pour un raccord sans gel), sans fin
ni Content-Length, à --debit-direct (celui de la mire par défaut). Comme le
vrai serveur, un 2e flux du même compte est accepté et le plus ancien est
coupé --delai-coupure secondes plus tard (14 par défaut).
Le guide (xmltv.php, gzip) est calculé autour de l'heure courante pour les
chaînes servies ; l'id « absente.test » n'y figure pas et
« sansprogramme.test » y figure sans programme. Il remonte à 3 h, ou 25 h pour
les chaînes à archive. get_simple_data_table&stream_id= donne les mêmes
programmes, de toute l'archive de la chaîne (tv_archive_duration jours) à
maintenant + 1 jour.

Replay : /timeshift/U/P/<minutes>/<AAAA-MM-JJ:HH-MM>/<id>.ts, début à l'heure
de Paris, répond 302 vers un autre hôte (localhost et 127.0.0.1 échangés, tout
autre hôte gardé) sur /t/v2.1.<jeton>/<id>.ts. Cette adresse sert la mire
--direct répétée (horodatages d'un .ts avancés à chaque tour), minutes ×
--debit-direct Kio, avec Content-Length et Range, à pleine vitesse (sauf
--debit) ; un programme en cours est coupé à maintenant.
Replays et directs d'un compte se coupent comme deux directs (le vrai serveur
n'a été vu que couper un direct à l'ouverture d'un replay). Non mesurés sur le
vrai serveur, 404 ici : début dans le futur, avant l'archive, chaîne sans
archive ou inconnue ; adresse mal formée : 400.

--arret-fin-entree arrête le serveur quand son entrée standard se ferme : le
banc des parcours meurt sans l'arrêter, le port est quand même libéré.
"""

import argparse
import base64
import calendar
import functools
import gzip
import json
import mimetypes
import os
import re
import shutil
import subprocess
import threading
import time
from contextlib import closing, contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, unquote, urlsplit
from xml.sax.saxutils import escape

RACINE = Path(__file__).resolve().parent.parent
FICHIERS = {
    'get_vod_categories': 'vod_categories.json',
    'get_vod_streams': 'vod_streams.json',
    'get_series_categories': 'series_categories.json',
    'get_series': 'series.json',
    'get_live_categories': 'live_categories.json',
    'get_live_streams': 'live_streams.json',
}
HTML = b'<html><body><h1>503 Service Unavailable</h1></body></html>'
FLUX = re.compile(r'^/(movie|series|live)/([^/]+)/([^/]+)/([^/.]+)[^/]*$')
QUALITE_HD = re.compile(r'\b(SD|HD)\b')
PLAGE = re.compile(r'^bytes=(\d*)-(\d*)$')
REPLAY = re.compile(r'^/timeshift/([^/]+)/[^/]+/([^/]+)/([^/]+)/([^/]+)\.ts$')
# Le jeton porte la durée servie (s) et le compte : rien à garder en mémoire.
JETON = re.compile(r'^/t/v2\.1\.(\d{1,7})-([0-9a-f]*)/\d+\.ts$')

# Secondes de direct envoyées d'un coup à l'ouverture, pour démarrer vite (à 2,
# mpv gelait 1 s vers la 5e seconde de la mire).
AVANCE_DIRECT = 4
# Guide : passé donné pour une chaîne sans archive et avec.
PASSE_GUIDE = 3 * 3600
PASSE_GUIDE_ARCHIVE = 25 * 3600
# Guide : durées (minutes) répétées sans fin depuis 1970, pour que les mêmes
# programmes reviennent à chaque requête.
DUREES = (30, 60, 45, 90, 75)
TITRES = (
    'Journal & météo',
    "L'été indien",
    'Le "grand" débat',
    'Cinéma de minuit',
    'Découverte',
    'Sport : le résumé',
    'Série à suivre',
)

flux_ouverts: dict[str, int] = {}
# Directs et replays ouverts par compte ; 'fin' : instant de la coupure prévue.
directs: dict[str, list[dict]] = {}
verrou = threading.Lock()


def decalage_paris(instant: float) -> int:
    """Secondes d'avance de l'heure de Paris sur UTC à cet instant."""
    # ponytail: règle européenne écrite ici plutôt que zoneinfo, qui exige sous
    # Windows le paquet tzdata.
    annee = time.gmtime(instant).tm_year

    def bascule(mois: int) -> int:
        """Dernier dimanche du mois (mars ou octobre), à 1 h UTC."""
        jour = 31 - (calendar.weekday(annee, mois, 31) + 1) % 7
        return calendar.timegm((annee, mois, jour, 1, 0, 0))

    return 7200 if bascule(3) <= instant < bascule(10) else 3600


def texte_paris(instant: float) -> str:
    return time.strftime(
        '%Y-%m-%d %H:%M:%S', time.gmtime(instant + decalage_paris(instant))
    )


def lire_debut(texte: str) -> int:
    """L'instant d'un début de replay, AAAA-MM-JJ:HH-MM à l'heure de Paris."""
    local = calendar.timegm(time.strptime(texte, '%Y-%m-%d:%H-%M'))
    return local - decalage_paris(local - 3600)


def est_ts(mire: Path) -> bool:
    with mire.open('rb') as f:
        return f.read(1) == b'\x47' and mire.stat().st_size % 188 == 0


def horodatages(paquets):
    """(position, est un PCR) de chaque horodatage de paquets TS entiers."""
    for i in range(0, len(paquets) - 187, 188):
        drapeaux, charge = paquets[i + 3], i + 4
        if drapeaux & 0x20:  # Champ d'adaptation, avec ou sans PCR.
            if paquets[charge] and paquets[charge + 1] & 0x10:
                yield i + 6, True
            charge += 1 + paquets[charge]
        # Début d'un paquet PES : PTS, puis DTS.
        if (
            paquets[i + 1] & 0x40
            and drapeaux & 0x10
            and charge + 19 <= i + 188
            and paquets[charge : charge + 3] == b'\x00\x00\x01'
        ):
            presents = paquets[charge + 7] >> 6
            if presents & 2:
                yield charge + 9, False
            if presents == 3:
                yield charge + 14, False


def lire_horodatage(o) -> int:
    return (
        (o[0] >> 1 & 7) << 30
        | o[1] << 22
        | o[2] >> 1 << 15
        | o[3] << 7
        | o[4] >> 1
    )


def decaler(paquets: bytes, ecart: int) -> bytes:
    """Les mêmes paquets TS, tous horodatages avancés de ecart (à 90 kHz)."""
    sortie = bytearray(paquets)
    for i, pcr in horodatages(paquets):
        o = sortie[i : i + 5]
        if pcr:  # 33 bits de poids fort, les 7 suivants gardés.
            v = ((int.from_bytes(o, 'big') >> 7) + ecart) % (1 << 33)
            sortie[i : i + 5] = (v << 7 | o[4] & 0x7F).to_bytes(5, 'big')
        else:
            v = (lire_horodatage(o) + ecart) % (1 << 33)
            sortie[i : i + 5] = (
                o[0] & 0xF1 | (v >> 30) << 1,
                v >> 22 & 0xFF,
                (v >> 15 & 0x7F) << 1 | 1,
                v >> 7 & 0xFF,
                (v & 0x7F) << 1 | 1,
            )
    return bytes(sortie)


@functools.cache
def periode_ts(mire: Path) -> int:
    """Durée d'une mire .ts à 90 kHz, à la seconde près ; 0 pour un autre
    fichier, répété alors tel quel."""
    if not est_ts(mire):
        return 0
    octets = mire.read_bytes()
    pts = [
        lire_horodatage(octets[i : i + 5])
        for i, pcr in horodatages(octets)
        if not pcr
    ]
    return round((max(pts) - min(pts)) / 90000) * 90000 if pts else 0


def lire_boucle(f, position: int, n: int, longueur: int, periode: int) -> bytes:
    """Au plus n octets à cette position du fichier répété sans fin. periode
    (.ts) : les horodatages avancent d'autant à chaque tour."""
    marge = position % 188 if periode else 0  # Réécrire des paquets entiers.
    tour, dans = divmod(position - marge, max(longueur, 1))
    f.seek(dans)
    voulu = (marge + n + 187) // 188 * 188 if periode else n
    bloc = f.read(min(voulu, longueur - dans))
    if tour and periode:
        bloc = decaler(bloc, tour * periode)
    return bloc[marge : marge + n]


def blocs_direct(mire: Path):
    """La mire sans fin. ffmpeg garde des horodatages continus d'une boucle à
    l'autre (sinon l'image gèle près d'une seconde à chaque raccord) ; sans
    lui, ou si le fichier n'est pas un .ts, les octets sont répétés."""
    ffmpeg = shutil.which('ffmpeg')
    if ffmpeg and est_ts(mire):
        commande = [ffmpeg, '-v', 'error', '-stream_loop', '-1', '-i',
                    str(mire), '-c', 'copy', '-f', 'mpegts', 'pipe:1']
        with subprocess.Popen(
            commande,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            # Sans console (banc d'intégration), pas de fenêtre par flux.
            creationflags=getattr(subprocess, 'CREATE_NO_WINDOW', 0),
        ) as processus:
            try:
                while bloc := processus.stdout.read(1 << 15):
                    yield bloc
            finally:
                processus.kill()
    else:
        while True:
            with mire.open('rb') as f:
                while bloc := f.read(1 << 15):
                    yield bloc


def coupe_a_l_heure(flux: dict) -> bool:
    return bool(flux['fin']) and time.monotonic() >= flux['fin']


def jours_archive(chaine: dict) -> int:
    if str(chaine.get('tv_archive')) != '1':
        return 0
    try:
        return int(chaine.get('tv_archive_duration'))
    except (TypeError, ValueError):
        return 0


def programmes(ident: str, debut: int, fin: int):
    """(début, fin, titre, résumé) des programmes d'une chaîne du guide qui
    touchent la période, les mêmes d'une requête à l'autre."""
    if ident in ('absente.test', 'sansprogramme.test'):
        return
    cycle = sum(DUREES) * 60
    # Décale les titres et les horaires d'une chaîne à l'autre.
    rang = sum(ident.encode())
    t = (debut // cycle - 1) * cycle + rang % 12 * 300
    n = t // cycle * len(DUREES)
    while t < fin:
        stop = t + DUREES[n % len(DUREES)] * 60
        if stop > debut:
            titre = TITRES[(n + rang) % len(TITRES)]
            yield t, stop, titre, f'Résumé de « {titre} ».' if n % 4 else ''
        t, n = stop, n + 1


def guide(chaines: list, maintenant: int) -> str:
    """Guide XML des chaînes, jusqu'à maintenant + 3 jours."""
    par_id: dict[str, dict] = {}
    archivees = set()
    for chaine in chaines:
        ident = chaine.get('epg_channel_id')
        if ident and str(ident) != 'absente.test':
            par_id.setdefault(str(ident), chaine)
            if jours_archive(chaine):
                archivees.add(str(ident))

    def x(valeur) -> str:
        return escape(str(valeur), {"'": '&apos;', '"': '&quot;'})

    def date(instant: int) -> str:
        return time.strftime('%Y%m%d%H%M%S +0100', time.gmtime(instant + 3600))

    annonces, emissions = [], []
    for ident, chaine in par_id.items():
        icone = chaine.get('stream_icon')
        annonces.append(
            f'<channel id="{x(ident)}">'
            f'<display-name>{x(chaine.get("name") or ident)}</display-name>'
            + (f'<icon src="{x(icone)}" />' if icone else '')
            + '</channel>'
        )
        passe = PASSE_GUIDE_ARCHIVE if ident in archivees else PASSE_GUIDE
        for t, stop, titre, resume in programmes(
            ident, maintenant - passe, maintenant + 3 * 86400
        ):
            desc = f'<desc>{x(resume)}</desc>' if resume else ''
            emissions.append(
                f'<programme start="{date(t)}" stop="{date(stop)}" '
                f'channel="{x(ident)}"><title>{x(titre)}</title>{desc}'
                '</programme>'
            )
    return (
        '<?xml version="1.0" encoding="utf-8" ?>'
        '<!DOCTYPE tv SYSTEM "xmltv.dtd">'
        '<tv generator-info-name="faux" generator-info-url="">'
        + ''.join(annonces + emissions)
        + '</tv>'
    )


def grille(chaine: dict, maintenant: int) -> list:
    """get_simple_data_table : toute l'archive de la chaîne et un jour à venir,
    champs et types relevés sur le vrai serveur."""
    ident = str(chaine.get('epg_channel_id') or '')
    if not ident:
        return []
    jours = jours_archive(chaine)
    limite = maintenant - jours * 86400

    def b64(texte: str) -> str:
        return base64.b64encode(texte.encode()).decode()

    entrees = []
    for t, stop, titre, resume in programmes(ident, limite, maintenant + 86400):
        # Commencé avant l'archive et fini : son début ne s'ouvre plus.
        if t < limite and stop <= maintenant:
            continue
        entrees.append({
            'id': str(len(entrees) + 1),
            'epg_id': '1',
            'title': b64(titre),
            'lang': 'fr',
            'start': texte_paris(t),
            'end': texte_paris(stop),
            'description': b64(resume),
            'channel_id': ident,
            'start_timestamp': t,
            'stop_timestamp': stop,
            'now_playing': int(t <= maintenant < stop),
            'has_archive': int(jours > 0 and stop <= maintenant),
        })
    return entrees


def infos_compte(utilisateur: str, mot_de_passe: str) -> dict:
    if utilisateur == 'refuse':
        return {'user_info': {'auth': 0}}
    maintenant = int(time.time())
    expire = utilisateur == 'expire'
    with verrou:
        actifs = flux_ouverts.get(utilisateur, 0)
    # Mêmes champs et mêmes types (nombres en texte) que le vrai serveur.
    return {
        'user_info': {
            'username': utilisateur,
            'password': mot_de_passe,
            'message': '',
            'auth': 1,
            'status': 'Expired' if expire else 'Active',
            'exp_date': str(maintenant + (-86400 if expire else 365 * 86400)),
            'is_trial': '0',
            'active_cons': str(actifs),
            'created_at': str(maintenant - 365 * 86400),
            'max_connections': '1',
            'allowed_output_formats': ['ts', 'hls'],
        },
        'server_info': {
            'url': 'localhost',
            'port': '8080',
            'server_protocol': 'http',
            'timezone': 'Europe/Paris',
            'timestamp_now': maintenant,
            'time_now': texte_paris(maintenant),
        },
    }


class Requete(BaseHTTPRequestHandler):
    donnees: Path
    video: Path | None
    video_hd: Path | None
    # Kio/s des vidéos, None : sans bride.
    debit: int | None = None
    direct: Path | None = None
    # Kio/s du direct : la mire .ts pèse 48,6 Mo pour 300 s.
    debit_direct = 160
    # Secondes avant la coupure : flux « coupe », et ancien flux d'un compte
    # qui en ouvre un autre (relevé sur le vrai serveur).
    duree_coupe = 15
    delai_coupure = 14
    # Listes chargées une fois : action -> entrées, et nom de chaque film.
    listes: dict[str, list] = {}
    noms_films: dict[str, str] = {}

    def do_GET(self):
        url = urlsplit(self.path)
        params = {k: v[0] for k, v in parse_qs(url.query).items()}
        if url.path.startswith('/t/'):
            return self.envoyer_replay(url.path)
        flux = FLUX.match(url.path)
        replay = REPLAY.match(url.path)
        if url.path in ('/player_api.php', '/xmltv.php'):
            utilisateur = params.get('username', '')
        elif flux:
            utilisateur = unquote(flux.group(2))
        elif replay:
            utilisateur = unquote(replay.group(1))
        elif url.path.startswith('/timeshift/'):
            return self.repondre(400, b'')
        else:
            return self.repondre(404, b'')

        if utilisateur == 'lent':
            time.sleep(5)
        elif utilisateur == 'muet':
            time.sleep(40)
        if utilisateur.isdigit() and len(utilisateur) == 3:
            return self.repondre(int(utilisateur), b'')
        if utilisateur == 'html':
            return self.repondre(200, HTML, 'text/html')

        if flux:
            return self.envoyer_video(utilisateur, flux.group(1), flux.group(4))
        if replay:
            return self.rediriger_replay(utilisateur, *replay.groups()[1:])
        if url.path == '/xmltv.php':
            return self.envoyer_guide(utilisateur)
        return self.api(params, utilisateur)

    def chaines(self, utilisateur: str) -> list:
        chaines = self.listes['get_live_streams']
        if utilisateur == 'sansarchive':
            return [
                dict(c, tv_archive=0, tv_archive_duration=0) for c in chaines
            ]
        return chaines

    def chaine(self, utilisateur: str, ident: str) -> dict:
        return next(
            (
                c for c in self.chaines(utilisateur)
                if str(c.get('stream_id')) == ident
            ),
            {},
        )

    def envoyer_guide(self, utilisateur: str):
        chaines = self.chaines(utilisateur)
        if utilisateur == 'sansguide':
            chaines = []
        corps = gzip.compress(guide(chaines, int(time.time())).encode(), 6)
        self.repondre(200, corps, 'text/xml', 'gzip')

    def api(self, params: dict, utilisateur: str):
        action = params.get('action')
        if utilisateur == 'refuse' or not action:
            corps = infos_compte(utilisateur, params.get('password', ''))
            return self.repondre(200, json.dumps(corps).encode())
        if action in ('get_vod_info', 'get_series_info'):
            nom = action.removeprefix('get_')
            cle = params.get('vod_id' if nom == 'vod_info' else 'series_id', '')
            # Une réponse enregistrée pour cet id si elle existe, sinon la
            # même pour tous : le titre ne correspondra pas, la structure si.
            # Chiffres seuls : l'id finit dans un chemin de fichier.
            fichier = self.donnees / f'{nom}_{cle}.json'
            if not cle.isdigit() or not fichier.is_file():
                fichier = self.donnees / f'{nom}.json'
        elif action == 'get_simple_data_table':
            chaine = self.chaine(utilisateur, params.get('stream_id', ''))
            corps = {'epg_listings': grille(chaine, int(time.time()))}
            return self.repondre(200, json.dumps(corps).encode())
        elif action in self.listes:
            entrees = (
                self.chaines(utilisateur)
                if action == 'get_live_streams'
                else self.listes[action]
            )
            categorie = params.get('category_id')
            if categorie is not None:
                entrees = [
                    e for e in entrees if str(e.get('category_id')) == categorie
                ]
            return self.repondre(200, json.dumps(entrees).encode())
        elif action in FICHIERS:
            fichier = trouver(self.donnees, FICHIERS[action])
        else:
            # Action inconnue : les vrais serveurs renvoient une liste vide.
            return self.repondre(200, b'[]')
        self.repondre(200, fichier.read_bytes())

    def envoyer_video(self, utilisateur: str, type_flux: str, ident: str):
        video = self.video
        nom = self.noms_films.get(ident, '') if type_flux == 'movie' else ''
        if self.video_hd is not None and QUALITE_HD.search(nom):
            video = self.video_hd
        if type_flux == 'live':
            video = self.direct
        if video is None:
            return self.repondre(404, b'')
        if type_flux == 'live':
            envoi = lambda: self.envoyer_direct(utilisateur, video)
        else:
            envoi = lambda: self.envoyer_plage(video, utilisateur == 'coupe')
        self.compter(utilisateur, envoi)

    def rediriger_replay(
        self, utilisateur: str, minutes: str, debut: str, ident: str
    ):
        try:
            duree = int(minutes) * 60
            depart = lire_debut(unquote(debut))
        except (ValueError, OverflowError, OSError):
            return self.repondre(400, b'')
        if duree <= 0:
            return self.repondre(400, b'')
        maintenant = int(time.time())
        jours = jours_archive(self.chaine(utilisateur, ident))
        if not maintenant - jours * 86400 <= depart < maintenant:
            return self.repondre(404, b'')
        # Fixée ici : la 2e adresse garde sa taille d'une requête à l'autre.
        secondes = min(duree, maintenant - depart)
        autre = {'localhost': '127.0.0.1', '127.0.0.1': 'localhost'}
        # Le port reçu est gardé : avec adb reverse il n'est pas celui d'écoute.
        hote = re.sub(
            r'^(localhost|127\.0\.0\.1)(?=:|$)',
            lambda m: autre[m.group(1)],
            self.headers.get('Host') or f'localhost:{self.server.server_port}',
        )
        jeton = f'{secondes}-{utilisateur.encode().hex()}'
        self.send_response(302)
        self.send_header('Location', f'http://{hote}/t/v2.1.{jeton}/{ident}.ts')
        self.send_header('Content-Type', 'text/html')
        self.send_header('Content-Length', '0')
        self.end_headers()

    def envoyer_replay(self, chemin: str):
        jeton = JETON.match(chemin)
        try:
            secondes = int(jeton.group(1))
            utilisateur = bytes.fromhex(jeton.group(2)).decode()
        except (AttributeError, ValueError):
            return self.repondre(400, b'')
        mire = self.direct
        if mire is None:
            return self.repondre(404, b'')
        # Un multiple de 188 : des paquets TS entiers.
        taille = secondes * self.debit_direct * 1024 // 188 * 188

        def envoi():
            periode = periode_ts(mire)
            with self.inscrit(utilisateur) as flux:
                self.envoyer_plage(
                    mire,
                    utilisateur == 'coupe',
                    taille,
                    'video/mp2t',
                    flux,
                    periode,
                )

        self.compter(utilisateur, envoi)

    def compter(self, utilisateur: str, envoi):
        """Un flux de plus pour le compte, le temps de l'envoi."""
        with verrou:
            actifs = flux_ouverts.get(utilisateur, 0)
            refuse = utilisateur == 'plein' and actifs >= 1
            if not refuse:
                flux_ouverts[utilisateur] = actifs + 1
        if refuse:
            return self.repondre(403, b'')
        try:
            envoi()
        except ConnectionError:
            pass  # Le lecteur a fermé ou sauté ailleurs dans la vidéo.
        finally:
            with verrou:
                flux_ouverts[utilisateur] -= 1

    @contextmanager
    def inscrit(self, utilisateur: str):
        """Inscrit un direct ou un replay : les plus anciens du compte seront
        coupés."""
        maintenant = time.monotonic()
        flux = {'fin': None}
        with verrou:
            ouverts = directs.setdefault(utilisateur, [])
            for ancien in ouverts:
                echeance = maintenant + self.delai_coupure
                ancien['fin'] = min(ancien['fin'] or echeance, echeance)
            ouverts.append(flux)
        try:
            yield flux
        finally:
            with verrou:
                ouverts.remove(flux)

    def envoyer_direct(self, utilisateur: str, mire: Path):
        """La mire en boucle jusqu'à ce que le lecteur ferme ou soit coupé."""
        with self.inscrit(utilisateur) as flux:
            maintenant = time.monotonic()
            if utilisateur == 'coupe':
                echeance = maintenant + self.duree_coupe
                flux['fin'] = min(flux['fin'] or echeance, echeance)
            self.send_response(200)
            self.send_header('Content-Type', 'video/mp2t')
            self.end_headers()
            debit = self.debit_direct * 1024
            envoye = 0
            with closing(blocs_direct(mire)) as blocs:
                for bloc in blocs:
                    if coupe_a_l_heure(flux):
                        break
                    self.wfile.write(bloc)
                    envoye += len(bloc)
                    # Calé sur l'horloge : les retards ne s'accumulent pas.
                    attente = (
                        maintenant + envoye / debit - AVANCE_DIRECT
                        - time.monotonic()
                    )
                    if attente > 0:
                        time.sleep(attente)

    def envoyer_plage(
        self,
        video: Path,
        coupe=False,
        taille=None,
        type_mime=None,
        flux=None,
        periode=0,
    ):
        """taille : plus grande que le fichier, il est répété (lire_boucle)."""
        longueur = video.stat().st_size
        taille = longueur if taille is None else taille
        debut, fin = 0, taille - 1
        plage = PLAGE.match(self.headers.get('Range', ''))
        if plage and plage.group(1):
            debut = int(plage.group(1))
            if plage.group(2):
                fin = min(int(plage.group(2)), fin)
        elif plage and plage.group(2):
            debut = max(taille - int(plage.group(2)), 0)
        if debut > fin:
            self.send_response(416)
            self.send_header('Content-Range', f'bytes */{taille}')
            self.send_header('Content-Length', '0')
            return self.end_headers()

        self.send_response(206 if plage else 200)
        type_mime = type_mime or mimetypes.guess_type(video.name)[0]
        self.send_header('Content-Type', type_mime or 'video/x-matroska')
        self.send_header('Accept-Ranges', 'bytes')
        self.send_header('Content-Length', str(fin - debut + 1))
        if plage:
            self.send_header('Content-Range', f'bytes {debut}-{fin}/{taille}')
        self.end_headers()
        # Coupé au milieu : l'en-tête annonce tout, la connexion se ferme
        # avant la fin.
        limite = taille // 2 if coupe and not plage else fin + 1
        position, arret = debut, min(fin + 1, limite)
        with video.open('rb') as f:
            while position < arret and not (flux and coupe_a_l_heure(flux)):
                n = min(arret - position, 1 << 16)
                bloc = lire_boucle(f, position, n, longueur, periode)
                if not bloc:
                    break
                self.wfile.write(bloc)
                position += len(bloc)
                if self.debit:
                    time.sleep(len(bloc) / (self.debit * 1024))
        if position <= fin:
            self.close_connection = True

    def repondre(
        self, code: int, corps: bytes, type_mime='application/json', encodage=None
    ):
        self.send_response(code)
        self.send_header('Content-Type', type_mime)
        if encodage:
            self.send_header('Content-Encoding', encodage)
        self.send_header('Content-Length', str(len(corps)))
        self.end_headers()
        self.wfile.write(corps)


def premiers_par_categorie(entrees: list, n: int) -> list:
    """Les n premières entrées de chaque catégorie, dans leur ordre."""
    vues: dict[str, int] = {}
    gardees = []
    for e in entrees:
        cle = str(e.get('category_id'))
        if vues.get(cle, 0) < n:
            vues[cle] = vues.get(cle, 0) + 1
            gardees.append(e)
    return gardees


def trouver(donnees: Path, nom: str) -> Path:
    """Le fichier de donnees, sinon la fixture : un vieux dump n'a pas tout."""
    fichier = donnees / nom
    return fichier if fichier.is_file() else RACINE / 'test' / 'fixtures' / nom


def charger(donnees: Path, max_par_categorie: int | None = None):
    """Lit les listes filtrables par catégorie."""
    Requete.donnees = donnees
    for action in ('get_vod_streams', 'get_series', 'get_live_streams'):
        fichier = trouver(donnees, FICHIERS[action])
        entrees = json.loads(fichier.read_text(encoding='utf-8'))
        if max_par_categorie is not None:
            entrees = premiers_par_categorie(entrees, max_par_categorie)
        Requete.listes[action] = entrees
    Requete.noms_films = {
        str(f.get('stream_id')): str(f.get('name') or '')
        for f in Requete.listes['get_vod_streams']
    }


def arreter_a_la_fin_de_l_entree():
    """Attend que celui qui tient l'entrée standard la ferme ou meure."""
    # os.read : sans le verrou de sys.stdin, qui gênerait les autres fils.
    while os.read(0, 1024):
        pass
    os._exit(0)


def principal():
    sondes = RACINE / 'probe'
    arguments = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    arguments.add_argument('--port', type=int, default=8080)
    arguments.add_argument(
        '--donnees',
        type=Path,
        default=sondes
        if (sondes / 'vod_streams.json').is_file()
        else RACINE / 'test' / 'fixtures',
    )
    arguments.add_argument(
        '--video',
        type=Path,
        default=sondes / 'mire.mkv' if (sondes / 'mire.mkv').is_file() else None,
    )
    arguments.add_argument(
        '--video-hd',
        type=Path,
        default=sondes / 'mire-720p.mkv'
        if (sondes / 'mire-720p.mkv').is_file()
        else None,
    )
    # L'émulateur Android TV perd quelques octets sur les gros transferts :
    # les listes complètes (8 Mo) y échouent, quelques centaines de Ko
    # passent presque toujours.
    arguments.add_argument(
        '--max-par-categorie',
        type=int,
        metavar='N',
        help='ne garder que les N premiers titres de chaque catégorie',
    )
    arguments.add_argument(
        '--debit',
        type=int,
        metavar='KIO_PAR_S',
        help="bride l'envoi des vidéos à ce débit",
    )
    arguments.add_argument(
        '--direct',
        type=Path,
        default=sondes / 'mire-720p.ts'
        if (sondes / 'mire-720p.ts').is_file()
        else None,
        help='mire .ts du direct et du replay',
    )
    arguments.add_argument(
        '--debit-direct',
        type=int,
        default=Requete.debit_direct,
        metavar='KIO_PAR_S',
        help='débit du direct, et taille des replays',
    )
    arguments.add_argument(
        '--delai-coupure',
        type=float,
        default=Requete.delai_coupure,
        metavar='S',
        help="délai avant de couper l'ancien direct ou replay d'un compte",
    )
    arguments.add_argument(
        '--arret-fin-entree',
        action='store_true',
        help="s'arrêter quand l'entrée standard se ferme",
    )
    a = arguments.parse_args()
    charger(a.donnees, a.max_par_categorie)
    Requete.video = a.video
    Requete.video_hd = a.video_hd
    Requete.debit = a.debit
    Requete.direct = a.direct
    Requete.debit_direct = a.debit_direct
    Requete.delai_coupure = a.delai_coupure
    # Sous Windows, SO_REUSEADDR laisse un second serveur écouter le même
    # port sans erreur, et l'ancien garde les connexions : sans lui, le
    # lancement échoue si un faux serveur tourne déjà.
    ThreadingHTTPServer.allow_reuse_address = os.name != 'nt'
    try:
        serveur = ThreadingHTTPServer(('0.0.0.0', a.port), Requete)
    except OSError:
        raise SystemExit(f'Le port {a.port} est déjà pris : un faux serveur '
                         'tourne peut-être encore.')
    if a.arret_fin_entree:
        threading.Thread(
            target=arreter_a_la_fin_de_l_entree, daemon=True
        ).start()

    print(f'Catalogue : {a.donnees}')
    print(f'Vidéo : {a.video or "aucune, les flux répondent 404"}')
    print(f'Vidéo des films SD et HD : {a.video_hd or "la même"}')
    if a.debit:
        print(f'Débit des vidéos : {a.debit} Kio/s')
    print(f'Direct : {a.direct or "aucune mire, les flux répondent 404"}')
    print(f'Écoute sur http://localhost:{a.port} (Ctrl+C pour arrêter)')
    try:
        serveur.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == '__main__':
    principal()
