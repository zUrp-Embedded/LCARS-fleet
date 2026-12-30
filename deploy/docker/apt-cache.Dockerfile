# SOURCE: deploy/docker/apt-cache.Dockerfile
# AUTHOR: bob
# STARDATE: 2026-10-17
# STATUS: le cache apt des jobs CI — un apt-cacher-ng bâti DANS le daemon embarqué du runner, par forge-runner.sh
#
# Bâti sur place depuis l'Ubuntu de l'archive, aucune image tierce : les paquets sont ceux que l'archive
# signe. Le contexte est ce fichier et la garde (apt-cache-guard.sh), que forge-runner.sh envoie en
# archive. L'étiquette est l'empreinte des deux (apt_cache_image, provision-lib.sh) : changer l'un
# rebâtit le cache à la passe suivante, ses données gardées (volume lcars-ci-apt-cache).
#
# La garde est le processus 1 : elle lance apt-cacher-ng, le relance quand lui seul répond en erreur à
# ce que l'amont sert en direct, et l'arrête si la relance n'y suffit pas (les jobs vont alors en
# direct). curl est sa sonde, bornée dans le temps.
FROM ubuntu:24.04
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends apt-cacher-ng curl \
 && rm -rf /var/lib/apt/lists/*
COPY apt-cache-guard.sh /usr/local/lib/lcars/apt-cache-guard.sh
USER apt-cacher-ng
EXPOSE 3142
CMD ["bash", "/usr/local/lib/lcars/apt-cache-guard.sh", "/usr/sbin/apt-cacher-ng", "-c", "/etc/apt-cacher-ng", "ForeGround=1"]
