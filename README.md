# Zapsáno

Fakturace pro české neplátce DPH na Macu. Jedna firma, české koruny, platba převodem. Aplikace běží lokálně. Na vyžádání odesílá IČO do veřejného registru ARES.

[Stáhnout aplikaci pro Apple Silicon](https://www.krzmnt.cz/aplikace/zapsano#download) · [Vydání na GitHubu](https://github.com/kurzmoment/zapsano/releases)

> **Aktualizace z 0.2.0** — Před instalací exportujte v původní verzi JSON zálohu a starou aplikaci ukončete. Verze 0.3 a 0.4 načtou dosavadní evidenci. Po prvním zápisu používá datový formát 2, který verze 0.2 neotevře. Původní zálohu si uschovejte. Nikdy nespouštějte nad stejnou evidencí současně starou a novou verzi.

![Přehled faktur na ukázkových datech](docs/screenshots/overview.png)

## První doklad

1. V **Nastavení → Firma** vyplňte jméno, osmimístné IČO a adresu. Můžete využít ARES. Údaje zkontrolujte a uložte.
2. V **Platbách** zadejte české číslo účtu nebo IBAN. Pokud vyplníte obojí, aplikace zkontroluje shodu. Ověřte si vlastníka účtu. QR je volitelné.
3. Ve **Fakturách** potvrďte návaznost na poslední vydané číslo, pokud přecházíte z jiného systému. Nová řada začíná aktuálním rokem a pořadím 1. Při změně roku potvrďte novou řadu. Nastavte splatnost, jednotku, symbol a případné texty.
4. Ve **Vzhledu PDF** zvolte barvu, případně přidejte logo v PNG či JPEG do 2 MB, maximálně 4096 × 4096 pixelů. Neutrální šablona neobsahuje logo autora.
5. Vyberte odběratele, vyplňte položky a před vystavením zkontrolujte náhled. PDF exportujte nebo vytiskněte. Odeslání zákazníkovi je na vás.

![Editor konceptu s ukázkovými daty](docs/screenshots/invoice.png)

## Evidence

Pokud už máte vystavené faktury, po spuštění se otevře Přehled. Ukazuje zaplacenou částku a zůstatek rozdělený podle splatnosti. V seznamu pod souhrnem můžete přepínat mezi posledními fakturami, neuhrazenými a těmi po splatnosti. Volba **Otevřít seznam** zachová vybraný filtr.

- Ukládejte koncepty, přesná desetinná množství, slevy a sazby. Přidání do ceníku je výchozím nastavením ruční.
- Import podporuje vybrané jednostránkové textové PDF iDokladu pro neplátce. První import do prázdné evidence může nastavit firmu. Platební účet pro nové faktury vyplňte zvlášť. Zkontrolujte IČO, částky a stav úhrady. U neznámého data platby není nutné vymýšlet datum.
- Částečné platby a storna mění zůstatek v evidenci. QR na původním dokladu zachovává původní celkovou částku.
- Vlastní doklad lze opravit, předchozí verze PDF zůstane dostupná v detailu. Archiv vyřadí doklad z aktivního přehledu a zachová jeho číslo a historii. U chybného importu nejprve stornujte případné úhrady.
- Aplikace nepokrývá DPH, účetnictví, přijaté faktury, zálohové ani opravné daňové doklady. Neprovádí platby. Projekt je ve vývoji.

## Data, zálohy a obnova

Vydaná aplikace používá složku `~/Library/Application Support/Faktura/`. Druhá instance používající stejnou evidenci se nespustí. Vývojová a ukázková data mají samostatné adresáře.

V **Nastavení → Data a zálohy** exportujte JSON včetně PDF a kontrolních součtů na bezpečné místo. **Zálohy nejsou šifrované.** Bezpečnostní kopie ve stejné složce nenahrazují externí zálohu. Před obnovou, úpravou vydané faktury, archivací nebo smazáním konceptu vzniká automatická kopie. Nová verze uchovává 20 posledních automatických kopií, starší soubory z verze 0.2 zachovává.

Obnova přijímá JSON i soubory `.fakturabackup`. Ověří vazby a čitelnost PDF a před nahrazením evidence ukáže souhrn. Potom výslovně potvrďte číslo v **Nastavení → Faktury**. Při chybě otevření databáze lze obnovit zálohu do samostatné složky. Původní soubory ponechte beze změny.

Záloha bez originálu PDF je odmítnuta. U vlastního dokladu ze starší instalace bez uloženého PDF umožňuje detail na výslovnou žádost vytvořit označenou rekonstrukci. U importů se originál negeneruje. Metadata se stále ukládají do jednoho záznamu, u velké evidence mohou být zálohy a zápisy náročné.

## Vývoj

macOS 15+, Swift 6 a odpovídající Xcode nebo Command Line Tools. Používají se frameworky Apple a místní balíček FakturaCore.

```sh
swift run Faktura --demo
swift run Faktura
swift test
swift test --package-path Packages/FakturaCore
zsh scripts/build-dmg.sh
```

Ukázkový režim ukládá syntetické doklady do `Zapsano-Demo`. Debug sestavení a spuštění z terminálu používají `Zapsano-Development`. V Xcode zvolte schéma Faktura a cíl My Mac. Skript sestaví aplikaci, DMG pro architekturu použitého Macu a soubor SHA-256 ve složce build. Jde o lokální podpis bez Developer ID a notarizace Apple.

Rozhraní najdete v `Faktura/Features`, úložiště v `Faktura/Persistence`, generování dokladů v `Faktura/Documents`, import a ARES v `Faktura/Services`. Výpočty jsou v `Packages/FakturaCore`. Historický experiment v `Prototypes/PersistenceProbe` není součástí produkční aplikace.

Pro příspěvky vytvořte samostatnou větev a přidejte testy změněných pravidel. Při změně dat popište migraci a kompatibilitu. Do repozitáře ani hlášení chyb nepřidávejte skutečné faktury, kontakty nebo zálohy.

[MIT](LICENSE) © 2026 Matěj Kratochvíl
