# 徐某 ASCII 视频工坊 · JavaEE MVC 网页版（纯 Servlet，无 JSP）

**README (Français)**  
Auteur : Xu Mou (249050433)  
Version 1.0 · 2026-12

## 1. Présentation

Convertit en temps réel vidéos et images en art ASCII couleur, avec lecture audio, réglage immédiat des
colonnes/FPS/volume/fond, et export FFmpeg en vidéo ASCII, PNG et texte. Chaque cellule fait 4×8 px et la luminance est
mappée sur 48 niveaux anticrénelés, en conservant le ratio. Tous les ports partagent les mêmes données de glyphes pour
un rendu identique au pixel près.

## 2. Modules et flux

- **Moteur**：Atlas de glyphes, mappage de luminance, mise à l'échelle des couleurs à teinte constante, détection FFmpeg
  et pipeline d'export.
- **Interface**：Ouverture/glisser-déposer, lecture, panneau de paramètres, progression et erreurs ; elle n'appelle que
  l'API publique.
- **Flux d'export**：Décodage FFmpeg → réduction à la grille → rendu des glyphes → encodage FFmpeg, en flux par tubes :
  la mémoire ne dépend pas de la durée.

## 3. Fonctionnalités

- Ouvrir/glisser MP4/MKV/AVI/MOV/WebM/images avec correction de rotation
- Lecture/pause/stop/déplacement, audio d'origine synchronisé
- Colonnes 10–800, FPS 1–60, volume et fond appliqués immédiatement
- Export MP4/MKV H.264/HEVC, NVENC/QSV/AMF auto puis repli CPU
- Export de l'image courante en PNG et TXT
- Ligne de commande : --probe / --render / --export-text / --export-video

## 4. Build et diffusion

Dépendances et build Release : FFmpeg est une version statique embarquée compressée, extraite au premier lancement dans
un dossier XyxAscii_*_runtime à côté de l'exe ; voir les commandes ci-dessus.

```bat
javac -encoding UTF-8 -cp servlet-api.jar -d webapp/WEB-INF/classes src/xyx/core/*.java src/xyx/web/*.java
copy webapp 到 Tomcat webapps/ROOT；端口 18766
python tools/make_sfx.py payload XyxAscii_javaee_runtime ...（Tomcat + JRE + FFmpeg 单文件）
```

## 5. Vérification zéro dépendance

Vérification zéro dépendance : copier l'exe sur un Windows hors ligne sans Python/JDK/.NET/FFmpeg ; l'interface doit
démarrer, --probe doit afficher résolution et durée, et le dossier d'exécution doit apparaître à côté de l'exe.

## 6. Correctif longues vidéos

Correctif des longues vidéos : l'ancien code terminait avec -shortest, ce qui coupait l'image si l'audio était plus
court tout en annonçant un succès. Le nouveau pipeline complète l'audio avec apad, vérifie le nombre réel d'images (
échec sous 98 %) et n'écrase jamais un fichier existant.

## 7. Usage

Utilisation et dépannage : vérifiez que la barre d'état indique FFmpeg prêt ; les erreurs sont explicites (encodeur
indisponible, images insuffisantes, écriture disque). La CLI est équivalente à l'interface.

## 8. Run

```
XyxAscii_javaee.exe（自动打开 http://127.0.0.1:18766/）
curl http://127.0.0.1:18766/api/health
```

---
徐某 · 249050433 · 本项目为课程作业重写，FFmpeg 遵循 GPL/LGPL，字库来自公共领域 font8x8。