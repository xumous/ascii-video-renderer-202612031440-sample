# Rendu vidéo ASCII XuMou — C++17 Win32 桌面版（VS/MinGW 双构建）

**Réécriture multiplateforme · C++17、Win32 API、GDI+、MinGW 静态链接、VS2022 工程**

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

| Module / fichier               | Rôle            | Responsabilité                                                            |
|--------------------------------|-----------------|---------------------------------------------------------------------------|
| `src/Engine/XuAsciiEngine.cpp` | Moteur de rendu | Atlas lookup, brightness mapping, 4x8 cell composition and TXT generation |
| `src/Media/XuFfmpeg.cpp`       | Média/ffmpeg    | Locate bundled ffmpeg, probe media, test encoders                         |
| `src/Media/XuPlayback.cpp`     | Lecture         | Decode rawvideo frames and play original audio                            |
| `src/Export/XuExport.cpp`      | Export          | Two-process export pipeline with frame/duration validation                |
| `src/Ui/XuMainWindow.cpp`      | Interface       | Window, canvas, controls, dialogs                                         |
| `src/Ui/XuExportDialog.cpp`    | Interface       | Window, canvas, controls, dialogs                                         |
| `src/Main/main.cpp`            | Entrée/CLI      | Entry point, command-line self-test and export                            |

Chaîne d'appels : interface → lecture → média → ffmpeg embarqué ; interface → export → moteur de rendu → double pipe
ffmpeg ; CLI → moteur/export. Tous partagent le même atlas et les mêmes fonctions.

## Dépendances et compilation (Release / runtime statique)

Dépendances : ffmpeg/ffprobe/ffplay sont une compilation compatible FFmpeg n9.0.2, fournie dans le dossier ffmpeg/ de
chaque version. Rien à installer sur la machine cible.

Commandes de compilation vérifiées :

```bat
powershell -ExecutionPolicy Bypass -File .\build.ps1
```

## Exécution et vérification zéro dépendance

Exécution depuis les sources :

```bat
dist\XyxAsciiWin32.exe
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

| File                                           | Size     |
|------------------------------------------------|----------|
| `cpp-win32-vs/dist_app/XyxAsciiWin32_App.exe`  | 637.8 MB |
| `cpp-win32-vs/dist_app/XyxAsciiWin32_App2.exe` | 637.8 MB |
| `cpp-win32-vs/dist/XyxAsciiWin32.exe`          | 0.8 MB   |
| `cpp-win32-vs/dist/XyxAsciiWin32_App2.exe`     | 0.8 MB   |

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

exe 仅 0.82MB，静态链接；所有图片读写用系统 GDI+。

---

Généré pour XuMou · 2026-12-03 · version cpp-win32-vs
