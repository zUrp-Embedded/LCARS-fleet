#!/usr/bin/env python3
# un dépôt apt et un cache apt-cacher-ng factices pour les témoins — l'amont sert des fichiers, le cache les garde sur disque
#
# USAGE  apt_cache_double.py amont <dossier> <racine>
#          sert les fichiers de <racine> tels qu'ils sont à chaque requête (GET, HEAD) ; absent : 404
#        apt_cache_double.py cache <dossier> <répertoire du cache>
#          un proxy HTTP : apt lui demande l'URL entière. Il range chaque fichier comme apt-cacher-ng —
#          <répertoire du cache>/<hôte:port>/<chemin>, et à côté <fichier>.head, l'en-tête de la réponse
#          de l'amont avec X-Original-Source, l'URL d'origine. Il refait la requête à l'amont pour
#          InRelease, Release et Release.gpg ; tout autre fichier déjà rangé est RESSERVI sans
#          revalidation : c'est la conduite qui a gardé un Packages.gz périmé des heures (24/11).
#   <dossier>/port           le port d'écoute, écrit au démarrage (127.0.0.1)
#   <dossier>/requests.jsonl une ligne JSON par requête : method, path, agent (User-Agent), served
#                            (cache : resservi de son répertoire, amont : servi par l'amont, absent : 404)

import json
import os
import sys
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit

ROLE, DOSSIER, RACINE = sys.argv[1], sys.argv[2], sys.argv[3]
VOLATILS = {"InRelease", "Release", "Release.gpg"}
DIRECT = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def noter(requete, servi):
    note = {"method": requete.command, "path": requete.path, "agent": requete.headers.get("User-Agent"), "served": servi}
    with open(os.path.join(DOSSIER, "requests.jsonl"), "a", encoding="utf-8") as f:
        f.write(json.dumps(note) + "\n")


def ranger(fichier, url, donnees):
    os.makedirs(os.path.dirname(fichier), exist_ok=True)
    with open(fichier + ".tmp", "wb") as f:
        f.write(donnees)
    os.rename(fichier + ".tmp", fichier)
    with open(fichier + ".head", "w", encoding="utf-8") as f:
        f.write(f"HTTP/1.1 200 OK\r\nContent-Length: {len(donnees)}\r\nX-Original-Source: {url}\r\n\r\n")


class Double(BaseHTTPRequestHandler):
    def envoyer(self, code, donnees):
        self.send_response(code)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Length", str(len(donnees)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(donnees)

    def amont(self):
        fichier = os.path.join(RACINE, urlsplit(self.path).path.lstrip("/"))
        if not os.path.isfile(fichier):
            noter(self, "absent")
            return self.envoyer(404, b"")
        noter(self, "amont")
        with open(fichier, "rb") as f:
            self.envoyer(200, f.read())

    def cache(self):
        url = urlsplit(self.path)
        fichier = os.path.join(RACINE, url.netloc, url.path.lstrip("/"))
        if os.path.basename(url.path) not in VOLATILS and os.path.isfile(fichier):
            noter(self, "cache")
            with open(fichier, "rb") as f:
                return self.envoyer(200, f.read())
        try:
            with DIRECT.open(self.path, timeout=10) as r:
                donnees = r.read()
        except urllib.error.HTTPError as e:
            noter(self, "absent")
            return self.envoyer(e.code, b"")
        except OSError:
            noter(self, "absent")
            return self.envoyer(502, b"")
        noter(self, "amont")
        ranger(fichier, self.path, donnees)
        self.envoyer(200, donnees)

    def do_GET(self):
        self.amont() if ROLE == "amont" else self.cache()

    do_HEAD = do_GET

    def log_message(self, *_):
        pass


serveur = ThreadingHTTPServer(("127.0.0.1", 0), Double)
with open(os.path.join(DOSSIER, "port.tmp"), "w", encoding="utf-8") as f:
    f.write(str(serveur.server_address[1]))
os.rename(os.path.join(DOSSIER, "port.tmp"), os.path.join(DOSSIER, "port"))
serveur.serve_forever()
