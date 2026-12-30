#!/usr/bin/env node
// Construit, depuis un dossier d'unités de règle, ce que le moteur de Modern Web Guidance 1.0.0
// (modern-web.mjs, search.mjs) lit à l'exécution : gen/ et guides/ d'une skill. Code à nous, pas
// du vendor : le moteur, lui, est l'archive npm épinglée (pin, vendor.sh), et le build de MWG n'est
// pas repris.
//
// USAGE  genere-index.mjs <unités> <skill>
//
//   <unités>  un dossier `<couche>/<name>.md`, couche metier, plateforme ou projet. Les fichiers posés
//             à sa racine (un README) et les entrées cachées ne sont pas des unités, et sont ignorés.
//   <skill>   le dossier de la skill, où le moteur est installé : gen/ y est réécrit, et guides/
//             remplacé par la copie des unités, à l'octet. Quand <unités> EST <skill>/guides,
//             l'index se reconstruit sur place et rien n'est copié.
//
// Une unité (format de 05-CLONE-EMBARQUE.md §3.4) : un frontmatter `name` (le nom du fichier),
// `description` (une ligne), `preuve` (M, T ou L), `plateformes` (une liste, vide pour une règle de
// metier), et rien d'autre ; puis le corps, dont les sections de niveau 2 sont `## Énoncé`,
// `## Raison` et `## Vérification`, dans cet ordre, chacune non vide. Ce qui précède `## Énoncé` (un
// titre, un bloc **Date** / **Statut**) est libre. Une unité qui s'en écarte est refusée, nommée, et
// RIEN n'est écrit : un index à moitié reconstruit servirait un corpus que personne n'a vu.
//
// Ce qui est produit, et pourquoi chaque fichier :
//   gen/guides.json                 ce que `list` rend, et la table où `retrieve` trouve la couche
//   gen/guide-chunks.json.gz        ce que `search` classe en BM25 : un morceau par unité
//   gen/guide-chunks.{i8,scale.f32} ses vecteurs denses, tous d'échelle nulle : le moteur saute un
//                                   vecteur nul, la recherche est donc BM25 seul
//   gen/query-words.{json,i8,f32}   la table des mots des requêtes, vide : elle ne sert que le dense,
//                                   et celle de MWG (7,5 Mo, apprise sur le vocabulaire web par
//                                   Gemini) ne rencontrerait aucun vecteur dans son espace
//   guides/<couche>/<name>.md       ce que `retrieve` rend : l'unité telle qu'elle est écrite
//
// Le tokenizer du moteur est en ASCII anglais ([a-z0-9][a-z0-9-]+) : « vérification » y devient
// `rification`. Le morceau indexé porte donc, en plus du texte, la forme sans accents de chaque mot
// accentué (« verification », « etat », « sur ») : la requête sans accent trouve la règle, et celle
// qui porte l'accent la trouve toujours par le texte. Ce morceau n'est jamais affiché.
//
// EXIT  0 écrit · 1 refus (une ligne par unité refusée) · 2 usage

import fs from "node:fs";
import path from "node:path";
import zlib from "node:zlib";

const COUCHES = ["metier", "plateforme", "projet"];
const SECTIONS = ["Énoncé", "Raison", "Vérification"];
const CHAMPS = ["name", "description", "preuve", "plateformes"];
const PREUVES = ["M", "T", "L"];
const NOM = /^[a-z0-9][a-z0-9-]*$/;
const PLATEFORME = /^[A-Za-z0-9._-]+$/;
// la dimension des vecteurs que search.mjs attend (une ligne de 256 octets par morceau)
const DIMENSION = 256;

class Refus extends Error {}

function usage() {
  process.stderr.write("usage: genere-index.mjs <unités> <skill>\n");
  process.exit(2);
}

function sansGuillemets(v) {
  const m = v.match(/^(["'])(.*)\1$/);
  return m ? m[2] : v;
}

function frontmatter(lignes) {
  const champs = {};
  let liste = null;
  lignes.forEach((ligne, i) => {
    if (ligne.trim() === "") return;
    const element = ligne.match(/^\s+-\s*(.*)$/);
    if (element) {
      if (liste === null) throw new Refus(`frontmatter, ligne ${i + 2} : un élément de liste hors de plateformes`);
      liste.push(sansGuillemets(element[1].trim()));
      return;
    }
    const m = ligne.match(/^([A-Za-z_][\w-]*):(?:\s+(.*))?$/);
    if (!m) throw new Refus(`frontmatter, ligne ${i + 2} illisible : ${ligne}`);
    const [, cle, brut] = m;
    const valeur = (brut ?? "").trim();
    if (!CHAMPS.includes(cle)) throw new Refus(`champ inconnu « ${cle} » (le format en a quatre : ${CHAMPS.join(", ")})`);
    if (cle in champs) throw new Refus(`champ « ${cle} » en double`);
    liste = null;
    if (cle !== "plateformes") {
      champs[cle] = sansGuillemets(valeur);
    } else if (valeur === "") {
      champs.plateformes = [];
      liste = champs.plateformes;
    } else if (/^\[.*\]$/.test(valeur)) {
      const dedans = valeur.slice(1, -1).trim();
      champs.plateformes = dedans === "" ? [] : dedans.split(",").map((p) => sansGuillemets(p.trim()));
    } else {
      throw new Refus(`plateformes n'est pas une liste : ${valeur}`);
    }
  });
  return champs;
}

function verifieChamps(champs, fichier, couche) {
  for (const cle of CHAMPS) {
    if (!(cle in champs)) throw new Refus(`champ « ${cle} » absent du frontmatter`);
  }
  const attendu = path.basename(fichier, ".md");
  if (!NOM.test(champs.name)) throw new Refus(`name « ${champs.name} » : minuscules, chiffres et tirets seulement`);
  if (champs.name !== attendu) throw new Refus(`name « ${champs.name} » n'est pas le nom du fichier (${attendu})`);
  if (champs.description === "") throw new Refus("description vide : c'est la ligne d'index que search et list rendent");
  if (!PREUVES.includes(champs.preuve)) throw new Refus(`preuve « ${champs.preuve} » : M, T ou L`);
  const mauvaise = champs.plateformes.find((p) => !PLATEFORME.test(p));
  if (mauvaise !== undefined) throw new Refus(`plateforme « ${mauvaise} » illisible`);
  if (couche === "metier" && champs.plateformes.length > 0) {
    throw new Refus("une règle de metier ne nomme aucune plateforme (plateformes: [])");
  }
}

// Les sections de niveau 2 du corps, hors blocs de code : exactement les trois, dans l'ordre. Rend
// les numéros de leurs lignes de titre.
function sections(corps) {
  const titres = [];
  let code = false;
  corps.forEach((ligne, i) => {
    if (/^\s*(```|~~~)/.test(ligne)) code = !code;
    if (code) return;
    const m = ligne.match(/^##\s+(.*?)\s*#*\s*$/);
    if (m) titres.push({ titre: m[1], ligne: i });
  });
  for (const t of titres) {
    if (!SECTIONS.includes(t.titre)) throw new Refus(`section inconnue « ## ${t.titre} » (le format en a trois : ${SECTIONS.join(", ")})`);
  }
  for (const s of SECTIONS) {
    const n = titres.filter((t) => t.titre === s).length;
    if (n === 0) throw new Refus(`section « ## ${s} » absente`);
    if (n > 1) throw new Refus(`section « ## ${s} » en double`);
  }
  if (titres.map((t) => t.titre).join("\n") !== SECTIONS.join("\n")) {
    throw new Refus(`sections dans le désordre : ${titres.map((t) => t.titre).join(", ")} (attendu : ${SECTIONS.join(", ")})`);
  }
  titres.forEach((t, k) => {
    const fin = k + 1 < titres.length ? titres[k + 1].ligne : corps.length;
    if (corps.slice(t.ligne + 1, fin).every((l) => l.trim() === "")) throw new Refus(`section « ## ${t.titre} » vide`);
  });
  return titres.map((t) => t.ligne);
}

// la forme sans accents d'un mot : ce que le tokenizer ASCII du moteur sait lire
function sansAccents(mot) {
  return mot
    .normalize("NFD")
    .replace(/\p{M}/gu, "")
    .replace(/œ/g, "oe")
    .replace(/Œ/g, "OE")
    .replace(/æ/g, "ae")
    .replace(/Æ/g, "AE")
    .replace(/ß/g, "ss");
}

function formesSansAccents(texte) {
  return (texte.match(/[\p{L}\p{N}]+(?:-[\p{L}\p{N}]+)*/gu) ?? [])
    .filter((mot) => /[^\x00-\x7F]/.test(mot))
    .map(sansAccents);
}

// le compte de jetons de search.mjs (countTokens), pour que tokenCount se lise comme chez MWG
function jetons(texte) {
  return (texte.match(/\w+|[^\w\s]/g) ?? []).length;
}

function litUnite(chemin, rel, couche) {
  let texte;
  try {
    texte = new TextDecoder("utf-8", { fatal: true }).decode(fs.readFileSync(chemin));
  } catch {
    throw new Refus("n'est pas en UTF-8");
  }
  const lignes = texte.replace(/\r\n/g, "\n").normalize("NFC").split("\n");
  if (lignes[0] !== "---") throw new Refus("ne s'ouvre pas sur un frontmatter (---)");
  const fermeture = lignes.indexOf("---", 1);
  if (fermeture === -1) throw new Refus("frontmatter non fermé (---)");
  const champs = frontmatter(lignes.slice(1, fermeture));
  verifieChamps(champs, rel, couche);
  const corps = lignes.slice(fermeture + 1);
  // Le morceau indexé : le titre et le texte des trois sections, sans leurs intitulés, que toutes
  // les unités portent, ni l'en-tête (**Date**…), que le hook pre-commit réécrit.
  const intitules = sections(corps);
  const titre = corps.slice(0, intitules[0]).find((l) => /^#\s/.test(l));
  const sens = corps.filter((_, i) => i > intitules[0] && !intitules.includes(i)).join("\n").trim();
  const indexe = [titre ? titre.replace(/^#\s+/, "") : "", sens].join("\n\n").trim();
  const formes = formesSansAccents(`${champs.description}\n${indexe}`);
  return {
    id: champs.name,
    description: champs.description,
    category: couche,
    tokenCount: jetons(indexe),
    chunkContent: formes.length > 0 ? `${indexe}\n\n${formes.join(" ")}` : indexe,
    source: chemin,
    rel,
  };
}

function litUnites(racine) {
  const unites = [];
  const refus = [];
  const entrees = fs.readdirSync(racine, { withFileTypes: true }).sort((a, b) => a.name.localeCompare(b.name));
  for (const e of entrees) {
    if (e.name.startsWith(".") || e.isFile()) continue;
    if (!e.isDirectory() || !COUCHES.includes(e.name)) {
      refus.push(`${e.name} : couche inconnue (${COUCHES.join(", ")})`);
      continue;
    }
    const dossier = path.join(racine, e.name);
    const fichiers = fs.readdirSync(dossier, { withFileTypes: true }).sort((a, b) => a.name.localeCompare(b.name));
    for (const f of fichiers) {
      const rel = `${e.name}/${f.name}`;
      if (f.name.startsWith(".")) continue;
      if (!f.isFile() || !f.name.endsWith(".md")) {
        refus.push(`${rel} : n'est pas une unité (<couche>/<name>.md, un fichier)`);
        continue;
      }
      try {
        unites.push(litUnite(path.join(dossier, f.name), rel, e.name));
      } catch (err) {
        if (!(err instanceof Refus)) throw err;
        refus.push(`${rel} : ${err.message}`);
      }
    }
  }
  const vus = new Map();
  for (const u of unites) {
    if (vus.has(u.id)) refus.push(`${u.rel} : name « ${u.id} » déjà pris par ${vus.get(u.id)}`);
    else vus.set(u.id, u.rel);
  }
  if (unites.length === 0 && refus.length === 0) refus.push(`${racine} : aucune unité (<couche>/<name>.md)`);
  return { unites, refus };
}

function ecrit(unites, racine, skill) {
  const gen = path.join(skill, "gen");
  const guides = path.join(skill, "guides");
  const fiche = ({ id, description, category, tokenCount }) => ({ id, description, category, featuresUsed: [], tokenCount });
  const morceaux = unites.map((u) => ({ ...fiche(u), chunkContent: u.chunkContent }));

  if (path.resolve(racine) !== path.resolve(guides)) {
    fs.rmSync(guides, { recursive: true, force: true });
    for (const u of unites) {
      fs.mkdirSync(path.join(guides, u.category), { recursive: true });
      fs.copyFileSync(u.source, path.join(guides, u.category, `${u.id}.md`));
    }
  }
  fs.rmSync(gen, { recursive: true, force: true });
  fs.mkdirSync(gen);
  fs.writeFileSync(path.join(gen, "guides.json"), `${JSON.stringify(unites.map(fiche), null, 2)}\n`);
  fs.writeFileSync(path.join(gen, "guide-chunks.json.gz"), zlib.gzipSync(JSON.stringify(morceaux), { level: 9 }));
  fs.writeFileSync(path.join(gen, "guide-chunks.i8"), Buffer.alloc(unites.length * DIMENSION));
  fs.writeFileSync(path.join(gen, "guide-chunks.scale.f32"), Buffer.alloc(unites.length * 4));
  fs.writeFileSync(path.join(gen, "query-words.json"), "[]\n");
  fs.writeFileSync(path.join(gen, "query-words.i8"), Buffer.alloc(0));
  fs.writeFileSync(path.join(gen, "query-words.scale.f32"), Buffer.alloc(0));
}

const [racine, skill, ...reste] = process.argv.slice(2);
if (!racine || !skill || reste.length > 0) usage();
if (!fs.statSync(racine, { throwIfNoEntry: false })?.isDirectory()) {
  process.stderr.write(`REFUS ${racine} : le dossier d'unités n'existe pas\n`);
  process.exit(1);
}
if (!fs.statSync(skill, { throwIfNoEntry: false })?.isDirectory()) {
  process.stderr.write(`REFUS ${skill} : le dossier de la skill n'existe pas\n`);
  process.exit(1);
}

const { unites, refus } = litUnites(racine);
if (refus.length > 0) {
  for (const r of refus) process.stderr.write(`REFUS ${r}\n`);
  process.stderr.write(`REFUS : ${refus.length} entrée(s) refusée(s) sous ${racine} — rien n'est écrit\n`);
  process.exit(1);
}
ecrit(unites, racine, skill);
const parCouche = COUCHES.map((c) => [c, unites.filter((u) => u.category === c).length]).filter(([, n]) => n > 0);
process.stdout.write(
  `INDEX ${unites.length} unité(s) (${parCouche.map(([c, n]) => `${c} ${n}`).join(", ")}) → ${path.join(skill, "gen")}\n`,
);
