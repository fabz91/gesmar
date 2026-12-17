'use strict';
// GES - relève automatique de l'onglet « Comptabilité » de l'intranet DIAPAR (17/12/2026).
// Chaque jour à midi (puis toutes les 30 min jusqu'à 20 h si ça échoue), pour chaque magasin réglé sur ce PC :
//  - connexion à l'intranet avec l'e-mail et le mot de passe du magasin (gardés par Windows, safeStorage) ;
//  - liste des 4 onglets : Relevés, État récapitulatif, Documents comptables, Alpha invoices ;
//  - téléchargement des documents pas encore présents dans %APPDATA%\GES\DIAPAR\<MAGASIN>\<ONGLET>\.
// GES ne fait JAMAIS « Valider » ni « Modifier » (PATCH /api/statements) : seulement lire la liste et télécharger.
// Attention (accepté par le gérant le 17/12) : le site marque chaque document téléchargé « téléchargé » (grisé).
const fs = require('fs');
const path = require('path');

const API = 'https://intranet.diapar.com:8080';
const TYPES = [
  { id: 'DOCUMENTS_COMPTABLES', nom: 'Documents comptables', dossier: 'DOCUMENTS COMPTABLES' },
  { id: 'RELEVES', nom: 'Relevés', dossier: 'RELEVES' },
  { id: 'ETAT_RECAPITULATIF', nom: 'État récapitulatif', dossier: 'ETAT RECAPITULATIF' },
  { id: 'ALPHA', nom: 'Alpha invoices', dossier: 'ALPHA' }
];
const MAGS = { bredis: { nom: 'BREDIS', client: '31927' }, clamart: { nom: 'CLAMART', client: '33207' } };
const DEPUIS = '2026-01-01'; // 1re relève : documents mis en ligne depuis le 1er janvier 2026
const HEURE = 12, HEURE_FIN = 20, REESSAI_MIN = 30, PAR_PAGE = 100, MAX_PAR_RELEVE = 3000;

module.exports = function (ctx) {
  const { safeStorage } = ctx;
  // 1.0.10 : appels faits par le réseau de Chromium (comme le navigateur), pas par celui de Node.
  // Le serveur DIAPAR (port 8080) n'envoie pas le certificat intermédiaire : Node refusait la connexion
  // (UNABLE_TO_VERIFY_LEAF_SIGNATURE) alors que le navigateur, lui, complète la chaîne avec Windows.
  const FETCH = ctx.fetch || fetch;
  const RACINE = ctx.dossier; // %APPDATA%\GES\DIAPAR
  const fichierEtat = path.join(RACINE, 'diapar.json');
  let E = lire();
  let enCours = null; // magasin en cours de relève
  const abonnes = new Set();

  function lire() {
    let o = {};
    try { o = JSON.parse(fs.readFileSync(fichierEtat, 'utf8')) || {}; } catch (e) { o = {}; }
    o.comptes = o.comptes || {}; o.etat = o.etat || {}; o.index = o.index || {};
    return o;
  }
  function ecrire() {
    try {
      fs.mkdirSync(RACINE, { recursive: true });
      const tmp = fichierEtat + '.tmp';
      fs.writeFileSync(tmp, JSON.stringify(E), 'utf8');
      fs.renameSync(tmp, fichierEtat);
    } catch (e) { console.error('diapar ecrire', e); }
  }
  const auj = () => { const d = new Date(); return d.getFullYear() + '-' + String(d.getMonth() + 1).padStart(2, '0') + '-' + String(d.getDate()).padStart(2, '0'); };
  const propre = (s) => String(s || 'document.pdf').replace(/[\\/:*?"<>|\u0000-\u001f]/g, '_').replace(/^\.+/, '').slice(0, 180) || 'document.pdf';
  const pause = (ms) => new Promise((r) => setTimeout(r, ms));

  function motDePasse(mag) {
    const c = E.comptes[mag];
    if (!c || !c.pw) return '';
    try { return safeStorage.decryptString(Buffer.from(c.pw, 'base64')); } catch (e) { return ''; }
  }
  function signaler() { const v = vue(); abonnes.forEach((f) => { try { f(v); } catch (e) {} }); }
  function etatMag(mag, o) { E.etat[mag] = Object.assign({}, E.etat[mag] || {}, o); ecrire(); signaler(); }

  // ---------- appels à l'intranet ----------
  async function appel(url, opts, ms) {
    const ac = new AbortController(); const t = setTimeout(() => ac.abort(), ms || 60000);
    try { return await FETCH(url, Object.assign({ signal: ac.signal }, opts)); }
    catch (e) { const x = new Error(e.name === 'AbortError' ? 'l\'intranet DIAPAR ne répond pas' : 'pas de connexion à l\'intranet DIAPAR (' + (e.cause && e.cause.code || e.message || e) + ')'); x.reseau = true; throw x; }
    finally { clearTimeout(t); }
  }
  async function connexion(mag) {
    const c = E.comptes[mag], pw = motDePasse(mag);
    if (!c || !c.email || !pw) throw new Error('identifiant ou mot de passe DIAPAR non réglé');
    const r = await appel(API + '/authentication_token', { method: 'POST', headers: { 'Content-Type': 'application/json; charset=UTF-8', Accept: 'application/json' }, body: JSON.stringify({ email: c.email.toLowerCase().trim(), password: pw.trim() }) });
    const j = await r.json().catch(() => ({}));
    if (!r.ok || !j.token) throw new Error(r.status === 401 || r.status === 400 ? 'e-mail ou mot de passe DIAPAR refusé' : 'connexion refusée par l\'intranet (' + r.status + ')');
    return j.token;
  }
  async function liste(jeton, type, page) {
    const q = new URLSearchParams({ page: String(page), itemsPerPage: String(PAR_PAGE), type, 'order[uploadDate]': 'desc' });
    const r = await appel(API + '/api/statements?' + q.toString(), { headers: { Authorization: 'Bearer ' + jeton, Accept: 'application/ld+json' } });
    if (r.status === 401) { const x = new Error('session DIAPAR expirée'); x.st = 401; throw x; }
    if (!r.ok) throw new Error('liste « ' + type + ' » refusée (' + r.status + ')');
    const j = await r.json();
    return { membres: j.member || j['hydra:member'] || [], total: +(j.totalItems != null ? j.totalItems : j['hydra:totalItems']) || 0 };
  }
  async function telecharger(jeton, doc) {
    const fp = String(doc.filepath || '');
    const rel = fp.indexOf(API) === 0 ? fp.slice(API.length) : fp.replace(/^https?:\/\/[^/]+/, '');
    const r = await appel(API + '/api/download/file?filepath=/' + encodeURIComponent(rel.split(API).pop() || ''), { headers: { Authorization: 'Bearer ' + jeton, Accept: '*' } }, 120000);
    if (r.status === 401) { const x = new Error('session DIAPAR expirée'); x.st = 401; throw x; }
    if (!r.ok) throw new Error('document indisponible (' + r.status + ')');
    return Buffer.from(await r.arrayBuffer());
  }

  // ---------- relève d'un magasin ----------
  async function relever(mag, pourquoi) {
    if (!MAGS[mag]) throw new Error('magasin inconnu');
    if (enCours) return { ok: false, msg: 'relève déjà en cours (' + MAGS[enCours].nom + ')' };
    enCours = mag;
    const debut = Date.now();
    etatMag(mag, { enCours: true, essai: debut, msg: 'Relève en cours…' });
    const idx = E.index[mag] = E.index[mag] || {};
    const autre = Object.keys(MAGS).filter((k) => k !== mag).map((k) => MAGS[k].client);
    let jeton = null, nouveaux = 0, erreurs = 0, vus = 0, autreMag = 0;
    const parType = {};
    try {
      jeton = await connexion(mag);
      for (const T of TYPES) {
        parType[T.id] = 0;
        let page = 1, fini = false;
        while (!fini) {
          let L;
          try { L = await liste(jeton, T.id, page); }
          catch (e) { if (e.st === 401) { jeton = await connexion(mag); L = await liste(jeton, T.id, page); } else throw e; }
          for (const d of L.membres) {
            const date = String(d.uploadDate || '').slice(0, 10);
            if (date && date < (E.depuis || DEPUIS)) { fini = true; break; }
            vus++;
            const id = String(d.id != null ? d.id : (d['@id'] || d.filename));
            const nomF = propre(d.filename || (id + '.pdf'));
            const dossier = path.join(RACINE, MAGS[mag].nom, T.dossier);
            const deja = idx[id];
            if (deja && fs.existsSync(path.join(RACINE, deja.chemin))) continue;
            // Sécurité : un document au numéro client de l'autre magasin n'est pas rangé ici (compte mal réglé ?)
            if (autre.some((n) => new RegExp('(^|[^0-9])' + n + '([^0-9]|$)').test(nomF)) && !nomF.includes(MAGS[mag].client)) { autreMag++; continue; }
            if (nouveaux >= MAX_PAR_RELEVE) { fini = true; break; }
            try {
              let buf;
              try { buf = await telecharger(jeton, d); }
              catch (e) { if (e.st === 401) { jeton = await connexion(mag); buf = await telecharger(jeton, d); } else throw e; }
              fs.mkdirSync(dossier, { recursive: true });
              let cible = path.join(dossier, nomF);
              if (fs.existsSync(cible) && fs.statSync(cible).size !== buf.length) cible = path.join(dossier, nomF.replace(/(\.[a-z0-9]+)?$/i, '-' + id + '$1'));
              fs.writeFileSync(cible, buf);
              idx[id] = { id, f: d.filename || nomF, type: T.id, date, statut: d.status || d.statut || '', chemin: path.relative(RACINE, cible), taille: buf.length, recu: new Date().toISOString() };
              nouveaux++; parType[T.id]++;
              if (nouveaux % 20 === 0) { etatMag(mag, { msg: 'Relève en cours… ' + nouveaux + ' document(s) reçu(s)' }); }
              await pause(150);
            } catch (e) { if (e.reseau) throw e; erreurs++; console.error('diapar doc', d.filename, e.message); }
          }
          if (L.membres.length < PAR_PAGE || page * PAR_PAGE >= L.total) fini = true;
          page++;
        }
      }
      const det = TYPES.filter((T) => parType[T.id]).map((T) => parType[T.id] + ' ' + T.nom).join(', ');
      const msg = nouveaux ? nouveaux + ' nouveau(x) document(s) : ' + det : 'Aucun nouveau document';
      etatMag(mag, { enCours: false, ok: true, jour: auj(), dernier: Date.now(), msg: msg + (erreurs ? ' · ' + erreurs + ' document(s) non téléchargé(s), réessai à la prochaine relève' : '') + (autreMag ? ' · ⚠️ ' + autreMag + ' document(s) d\'un autre magasin ignoré(s) : vérifiez l\'e-mail réglé' : ''), nouveaux, total: Object.keys(idx).length, duree: Math.round((Date.now() - debut) / 1000), pourquoi: pourquoi || '' });
      return { ok: true, nouveaux, msg };
    } catch (e) {
      etatMag(mag, { enCours: false, ok: false, dernier: Date.now(), msg: '⚠️ ' + e.message + (nouveaux ? ' (' + nouveaux + ' document(s) reçu(s) avant l\'erreur)' : ''), total: Object.keys(idx).length });
      return { ok: false, nouveaux, msg: e.message };
    } finally { enCours = null; ecrire(); signaler(); }
  }

  // ---------- planning : à midi, puis réessai toutes les 30 min jusqu'à 20 h ----------
  async function tic() {
    const h = new Date().getHours();
    if (h < HEURE || h >= HEURE_FIN || enCours) return;
    for (const mag of Object.keys(MAGS)) {
      const c = E.comptes[mag]; if (!c || !c.email || !c.pw) continue;
      const s = E.etat[mag] || {};
      if (s.jour === auj()) continue;
      if (s.essai && Date.now() - s.essai < REESSAI_MIN * 60000 && new Date(s.essai).toDateString() === new Date().toDateString()) continue;
      await relever(mag, 'auto');
    }
  }
  setTimeout(() => { tic().catch(() => {}); setInterval(() => tic().catch(() => {}), 60000); }, 20000);

  // ---------- ce que voient la fenêtre de réglage et les logiciels ----------
  function vue() {
    const o = {};
    for (const mag of Object.keys(MAGS)) {
      const c = E.comptes[mag] || {}, s = E.etat[mag] || {};
      o[mag] = { nom: MAGS[mag].nom, email: c.email || '', pwOk: !!c.pw, enCours: enCours === mag, ok: s.ok, msg: s.msg || '', dernier: s.dernier || 0, jour: s.jour || '', nouveaux: s.nouveaux || 0, total: Object.keys(E.index[mag] || {}).length };
    }
    return { mags: o, heure: HEURE, depuis: E.depuis || DEPUIS, dossier: RACINE, chiffrement: safeStorage.isEncryptionAvailable() };
  }
  function regler(mag, email, pw) {
    if (!MAGS[mag]) throw new Error('magasin inconnu');
    const c = E.comptes[mag] = E.comptes[mag] || {};
    c.email = String(email || '').trim();
    if (pw) {
      if (!safeStorage.isEncryptionAvailable()) throw new Error('Windows ne peut pas protéger le mot de passe sur ce PC');
      c.pw = safeStorage.encryptString(String(pw)).toString('base64');
    }
    if (!c.email) { delete E.comptes[mag]; }
    // nouveau compte : la relève du jour sera refaite
    if (E.etat[mag]) delete E.etat[mag].jour;
    ecrire(); signaler();
    return vue();
  }
  // Documents reçus d'un magasin, du plus récent au plus ancien (pour les logiciels : GESMAR, GESCOUNT…)
  function documents(mag, apres) {
    const idx = E.index[mag] || {};
    return Object.values(idx).filter((d) => !apres || (d.recu || '') > apres).sort((a, b) => (b.date || '').localeCompare(a.date || '') || (b.recu || '').localeCompare(a.recu || ''))
      .map((d) => Object.assign({}, d, { magasin: MAGS[mag] ? MAGS[mag].nom : mag }));
  }
  function contenu(mag, id) {
    const d = (E.index[mag] || {})[String(id)];
    if (!d) throw new Error('document inconnu');
    const p = path.resolve(RACINE, d.chemin);
    if (p.indexOf(path.resolve(RACINE) + path.sep) !== 0) throw new Error('chemin refusé');
    const b = fs.readFileSync(p);
    return new Uint8Array(b.buffer, b.byteOffset, b.length);
  }
  return { vue, regler, relever, documents, contenu, abonner: (f) => { abonnes.add(f); return () => abonnes.delete(f); }, MAGS, TYPES };
};
