# Rendu vidéo ASCII XuMou — 仓颉 Cangjie 桌面版

**Réécriture multiplateforme · Cangjie 1.2.1、Win32 FFI、静态链接**

语言 / Language / 言語 / Langue / 언어 / Sprache / Язык: 中文 | English | 日本語 | Français | 한국어 | Deutsch | Русский

![ASCII sample](docs/ascii_sample.png)

## Fonctionnalités

- Ouvrir ou glisser une vidéo (mp4/avi/mkv/mov/wmv/flv/webm/m4v…) ou une image (bmp/png/jpg/gif/webp).
- Lecture / pause / arrêt ASCII avec son d'origine et volume 0-100.
- 10 à 800 colonnes (300 par défaut), cellules 4×8 fixes, proportions toujours conservées.
- Fréquence 1-60 fps (24 par défaut) ; remplissage de la couleur de fond optionnel.
- Enregistrer l'image ASCII en PNG/JPEG ; exporter l'image courante en TXT.
- Exporter toute la vidéo : H.264/HEVC, MP4/MKV, 3 qualités, NVENC/QSV/AMF avec repli CPU, audio, progression et
  annulation.
- Correctif longues vidéos : audio complété, la durée vidéo décide de la fin ; double vérification images/durée, jamais
  de faux « terminé ».
- Les exports de même nom deviennent _1/_2, jamais d'écrasement ; fichier temporaire puis renommage atomique.
- Glisser-déposer, raccourcis (Ctrl+O/S/E/T, Espace, Ctrl+Q), boîte À propos, signé XuMou.

## Modules et appels

| Module / fichier   | Rôle            | Responsabilité                                                            |
|--------------------|-----------------|---------------------------------------------------------------------------|
| `src/main.cj`      | Entrée/CLI      | Entry point, command-line self-test and export                            |
| `src/xu_gui.cj`    | Interface       | Window, canvas, controls, dialogs                                         |
| `src/xu_dialog.cj` | Interface       | Window, canvas, controls, dialogs                                         |
| `src/xu_win32.cj`  | Média/ffmpeg    | Locate bundled ffmpeg, probe media, test encoders                         |
| `src/xu_ffmpeg.cj` | Média/ffmpeg    | Locate bundled ffmpeg, probe media, test encoders                         |
| `src/xu_export.cj` | Export          | Two-process export pipeline with frame/duration validation                |
| `src/xu_ascii.cj`  | Moteur de rendu | Atlas lookup, brightness mapping, 4x8 cell composition and TXT generation |
| `src/xu_png.cj`    | Atlas/données   | Embedded 3391-byte glyph atlas and shared data                            |

Chaîne d'appels : interface → lecture → média → ffmpeg embarqué ; interface → export → moteur de rendu → double pipe
ffmpeg ; CLI → moteur/export. Tous partagent le même atlas et les mêmes fonctions.

## Dépendances et compilation (Release / runtime statique)

Dépendances : ffmpeg/ffprobe/ffplay sont une compilation compatible FFmpeg n9.0.2, fournie dans le dossier ffmpeg/ de
chaque version. Rien à installer sur la machine cible.

Commandes de compilation vérifiées :

```bat
runtime\cangjie\bin\cjc.exe src\*.cj -o dist\xu_ascii_cangjie.exe -O2 -s --static --static-std --link-options \"-luser32 -lgdi32 -lcomdlg32 -lshell32 -static\"; python ..\shared\pack_sfx.py --folder dist_pack --entry xu_ascii_cangjie.exe --output dist_app\xu_ascii_cangjie_single.exe --icon assets\App.ico
```

## Exécution et vérification zéro dépendance

Exécution depuis les sources :

```bat
dist\xu_ascii_cangjie.exe
```

Vérification hors ligne (Windows 10/11 x64) : copier l'exe unique de dist_app dans un dossier quelconque d'une machine
vierge, lancer --selftest et obtenir le code 0. Seul un dossier frère <exe>_runtime est créé.

-
    1. Copier l'exe unique de dist_app sur la machine cible (aucun runtime requis).
-
    2. Double-cliquer puis glisser une vidéo de test pour voir l'ASCII.
-
    3. Fichier → Exporter la vidéo ASCII, choisir un chemin, attendre 100 %.
-
    4. Ligne de commande : exe --selftest ; code 0 = tout est bon.

## Correctif d'export des longues vidéos

1. Cause : l'original utilisait -shortest seul, la sortie était coupée à la piste audio plus courte alors que ffmpeg
   terminait normalement.
2. Correctif 1 : -af apad complète l'audio, -shortest termine à la longueur vidéo.
3. Correctif 2 : comptage des images ; si écrit < attendu(durée×fps)×0,98, échec « export interrompu » et suppression du
   fichier partiel.
4. Correctif 3 : nouvelle sonde de durée après encodage (tolérance 1,5%).
5. Correctif 4 : fichier temporaire + renommage atomique ; même nom devient _1/_2.
6. Correctif 5 : annulation/erreur tue les deux processus et nettoie ; compteurs 64 bits et streaming.

## Artefacts de publication

Artefacts réellement présents dans le projet (tailles à la génération) :

| File                                                        | Size     |
|-------------------------------------------------------------|----------|
| `cangjie-desktop/dist_app/xu_ascii_cangjie_single.exe`      | 641.6 MB |
| `cangjie-desktop/dist_app/xu_ascii_cangjie_single_App.exe`  | 641.6 MB |
| `cangjie-desktop/dist_app/xu_ascii_cangjie_single_App2.exe` | 641.6 MB |
| `cangjie-desktop/dist/xu_ascii_cangjie.exe`                 | 3.8 MB   |

## FAQ

**ffmpeg introuvable ?**

Vérifier ffmpeg/ffmpeg.exe à côté de l'exe ou dans le dossier _runtime extrait ; sinon le localiser dans la boîte
d'export.

**Export très long ?**

Les longues vidéos sont rendues image par image (24 fps) ; progression affichée, annulation sans fichier partiel.

**Sortie plus courte que la source ?**

Cette version vérifie images et durée ; en cas d'anomalie elle signale « export interrompu ».

**Fonctionne sous Linux ?**

Les sources desktop sont portables ; ce build est vérifié sous Windows. Recompiler sous Linux avec la chaîne native.

## Limites connues

仓颉 SDK 1.2.1 已下载到 runtime/cangjie；程序 3.8MB，仅依赖系统 DLL。

---

Généré pour XuMou · 2026-12-03 · version cangjie-desktop
