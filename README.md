# CouchPlay

Lecteur vidéo personnel pour Windows, Android et Android TV, écrit en Flutter.

## Installer

Télécharger la dernière version dans les [Releases](https://github.com/R0baiyn/couchplay/releases) :

- Windows : `couchplay-<version>-windows-setup.exe` (installateur) ou `couchplay-<version>-windows-portable.zip` (sans installation) ;
- Android et Android TV : `couchplay-<version>-android-arm64.apk` pour la plupart des appareils, `couchplay-<version>-android-armv7.apk` pour les plus anciens.

Ensuite l'app se met à jour seule : elle propose chaque nouvelle version au démarrage.

## Compiler

Prérequis : Flutter 3.47.8 (stable), Visual Studio Build Tools avec la charge « Développement desktop en C++ » (Windows), SDK Android avec le NDK (Android).

```sh
flutter pub get
flutter build windows
flutter build apk
```

## Licence

Tous droits réservés : voir [`LICENSE`](LICENSE). Les composants tiers gardent leurs propres licences, affichées dans l'app (Réglages, « Licences »).

## Essayer sans le vrai serveur

`tools/faux-serveur.py` imite le serveur du fournisseur (Python 3.10+, sans dépendance) :

```sh
python -I tools/faux-serveur.py
```

Dans l'app : hôte `http://localhost:8080` (ou `http://<IP du PC>:8080` depuis le téléphone), mot de passe quelconque. Le nom d'utilisateur choisit le comportement (`refuse`, `expire`, `lent`, `muet`, `html`, `plein`, un code HTTP comme `429`…), détaillé en tête du script. Le catalogue vient de `probe/` s'il existe, sinon de `test/fixtures/` ; la vidéo jouée est `probe/mire.mkv` ou celle passée avec `--video`. Vérification : `python -I tools/test_faux_serveur.py`.
