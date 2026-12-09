# GLPI Conseq (glpi-conseq): konfigurační příručka

Verze dokumentu 1.0 · 9. 12. 2026 · aplikace GLPI 12.0.3 · namespace `conseq`

Příručka shrnuje všechna nastavení aplikace, kde se mění a co způsobují. Postup instalace je v *glpi-conseq-instalacni-prirucka*, přehled parametrů po složkách v *glpi-conseq-LLD.xlsx*.

> **⟦OVĚŘIT⟧** označuje hodnotu, kterou je nutné zkontrolovat v běžícím clusteru (z repozitáře ji nelze potvrdit). Tajné údaje jsou uvedeny jen jako název Secretu a klíče.

## 1. Kde se co nastavuje

| Vrstva | Soubor / nástroj | Co určuje |
|---|---|---|
| Build image | `Dockerfile`, `.dockerignore` | Základ PHP 8.3 + Apache, rozšíření PHP, vhost, `php.ini` |
| Kubernetes objekty aplikace | bc-designer (formulář aplikace) | Deployment, Service, Ingress, repliky, port, health, proměnné prostředí |
| Databáze | `docker/k8s/mariadb.yaml` | MariaDB, zdroje, úložiště |
| Úložiště aplikace | `docker/k8s/glpi-storage*.yaml` | PVC `glpi-data` a jeho připojení |
| Ingress, TLS | `docker/k8s/ingress.yaml` | Hostname, issuer, limity |
| DNS clusteru | `docker/k8s/coredns-fix.yaml` | Překlad `*.sslip.io` uvnitř clusteru |
| Aplikace GLPI | Webové rozhraní, `php bin/console config:set` | Entity, uživatelé, e-mail, LDAP/SSO, API |
| Tajné údaje | Secrety `mariadb-auth`, `glpi-conseq-pull`, soubor `config/glpicrypt.key` | Hesla DB, přístup k ghcr.io, šifrování uložených hesel |

## 2. Image a build

### 2.1 Rozšíření PHP a základ

| Položka | Hodnota | Poznámka |
|---|---|---|
| Základní image | `php:8.3-apache-bookworm` | GLPI 12.0.3 vyžaduje PHP ≥ 8.3 (podporováno do 8.6) |
| Nainstalovaná rozšíření | `gd intl mysqli zip bcmath opcache exif ldap bz2` | Ostatní povinná (`curl`, `mbstring`, `xml`…) jsou součástí image |
| Apache moduly | `rewrite`, `headers` | Pro přepis na `index.php` a hlavičky |
| Build | 3 fáze (`base`, `build`, `runtime`) | Ve fázi `build` composer + npm; výsledný image neobsahuje `node_modules`, `.git`, `tests` |
| Uživatel za běhu | `www-data` | Kontejner neběží jako root, proto port 8080 |

### 2.2 PHP (`/usr/local/etc/php/conf.d/glpi.ini`)

| Direktiva | Hodnota | Komentář |
|---|---|---|
| `memory_limit` | `256M` | Pro velké importy a inventáře zvyšte (a zvyšte limit paměti podu) |
| `upload_max_filesize` | `20M` | Maximální příloha |
| `post_max_size` | `25M` | Musí být ≥ `upload_max_filesize`; shoduje se s `proxy-body-size: 25m` na Ingressu |
| `max_execution_time` | `60` | Sekundy |
| `max_input_vars` | `5000` | GLPI má dlouhé formuláře |
| `expose_php` | `0` | Skrývá verzi PHP v hlavičkách |
| `session.cookie_httponly` | `1` | Cookie nedostupná skriptům |

Chybí `session.cookie_secure=1`. Protože TLS končí na Ingressu a Apache vidí HTTP, GLPI ho nastavuje podle `X-Forwarded-Proto`; pro jistotu lze přidat do `glpi.ini` `session.cookie_secure=1` a `session.cookie_samesite=Lax` (vyžaduje nový build).

Změnu direktivy provedete úpravou řetězce `printf` s `glpi.ini` v `Dockerfile`, novým buildem a nasazením. Pro dočasné ladění stačí `kubectl exec` a `php -i`.

### 2.3 Apache (`/etc/apache2/sites-available/glpi.conf`)

- Virtuální host na portu **8080**, `DocumentRoot /var/www/glpi/public`.
- `RewriteRule ^(.*)$ index.php [QSA,L]` pro neexistující soubory.
- `SetEnvIf Authorization … HTTP_AUTHORIZATION`, nutné pro **API GLPI** (hlavička `Authorization` jinak do PHP nedorazí).
- `ServerTokens Prod`, `ServerSignature Off`.
- Logy (přístupový i chybový) jdou na stdout/stderr, čtou se přes `kubectl logs` a sbírá je Filebeat.

## 3. Nasazení aplikace (bc-designer)

| Parametr | Hodnota | Poznámka |
|---|---|---|
| Deployment / Service / Ingress | `glpi-conseq` | štítek `bc-app=glpi-conseq` |
| Namespace | `conseq` | |
| Image | `ghcr.io/romeo0012/glpi-conseq:<sha7>` | změna jen přes bc-designer (nové nasazení) |
| Port kontejneru / Service | `8080` / `80` | Service přesměruje 80 → 8080 |
| Repliky | **⟦OVĚŘIT⟧** (doporučeno 2 po připojení RWX úložiště) | Strategie RollingUpdate, `maxUnavailable: 0`, `maxSurge: 1` |
| Umístění | `nodeSelector: bc-role=app`, `topologySpreadConstraints` podle uzlu | |
| Pull secret | `glpi-conseq-pull` | vytvořen z GitHub tokenu |
| Zdroje (nastavuje bc-designer) | requests `50m` / `64Mi`, limit paměti `512Mi` | Pro GLPI je to málo: viz kapitola 9 |
| Readiness probe | HTTP `GET <cesta>` na 8080, nebo TCP, pokud cesta není zadaná, začátek po 3 s, perioda 5 s | Doporučená cesta `/` |
| Proměnné prostředí | volitelné, ConfigMap `glpi-conseq-env`; tajné jako Secret `glpi-conseq-secret` | GLPI je nepotřebuje, konfigurace je v souborech na PVC |

Úprava formuláře v bc-designeru a nové **Jen nasadit image** použije změny. Zdroje podu (CPU, paměť) bc-designer nemění; zvýšíte je jednorázově `kubectl set resources` (kapitola 9) a po každém dalším nasazení z bc-designeru je nutné ověřit, zda zůstaly.

## 4. Databáze

### 4.1 MariaDB (`docker/k8s/mariadb.yaml`)

| Položka | Hodnota |
|---|---|
| Verze / engine | `mariadb:11.4`, InnoDB (GLPI vyžaduje MariaDB ≥ 10.11 nebo MySQL ≥ 8.0) |
| Znaková sada / collation | `utf8mb4` / `utf8mb4_unicode_ci` (argumenty serveru) |
| Databáze / uživatel | `glpi` / `glpi` |
| Secret | `mariadb-auth`: klíče `root-password`, `password` |
| Service | `mariadb` (ClusterIP, 3306) |
| Úložiště | PVC `data-mariadb-0` (volumeClaimTemplate), 10 GiB, `ReadWriteOnce`, `nfs` |
| Zdroje | requests `250m` / `512Mi`, limit paměti `1Gi` |
| Probes | readiness `healthcheck.sh --connect --innodb_initialized` (20 s), liveness `--connect` (60 s) |

### 4.2 Připojení GLPI k databázi

Parametry spojení jsou v `config/config_db.php` (na PVC `glpi-data`), vytvořil je `database:install`: `dbhost=mariadb`, `dbuser=glpi`, `dbdefault=glpi`. Změna hesla databáze:

1. `kubectl -n conseq exec mariadb-0 -- sh -c 'mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" -e "ALTER USER \"glpi\"@\"%\" IDENTIFIED BY \"<NOVÉ>\";"'`
2. aktualizujte klíč `password` v Secretu `mariadb-auth`,
3. upravte heslo v GLPI: `php bin/console database:configure --db-host=mariadb --db-name=glpi --db-user=glpi --db-password=<NOVÉ> --reconfigure --no-interaction`.

Nové heslo nezapisujte do historie shellu (použijte `read -s`).

### 4.3 Doporučené ladění MariaDB

Výchozí nastavení stačí pro desítky tisíc položek CMDB. Při větším objemu přidejte do `args` StatefulSetu: `--innodb-buffer-pool-size=512M` (nastavit na ~50 % limitu paměti), `--max-connections=200`, `--innodb-flush-log-at-trx-commit=1` (ponechat kvůli bezpečnosti dat).

## 5. Úložiště

| PVC | Velikost / režim | Obsah |
|---|---|---|
| `glpi-data` | 5 GiB / RWX / `nfs` | `config` (včetně `glpicrypt.key`, `config_db.php`), `files` (přílohy, dokumenty, cache, session, logy), `plugins`, `marketplace` |
| `data-mariadb-0` | 10 GiB / RWO / `nfs` | Data MariaDB |

Připojení přes `docker/k8s/glpi-storage-patch.yaml`: `fsGroup: 33` (skupina `www-data`) a čtyři `subPath` připojení. Důsledky:

- Obsah `plugins` a `marketplace` z image je zakrytý PVC; pluginy se instalují na PVC (webové **Marketplace** nebo ručním kopírováním).
- Session PHP jsou v `files/_sessions` na RWX úložišti, díky tomu přežijí restart a sdílí je repliky.
- Kapacitu hlídejte: `kubectl -n conseq exec deploy/glpi-conseq -- df -h /var/www/glpi/files`. Zvětšení PVC: `kubectl -n conseq patch pvc glpi-data -p '{"spec":{"resources":{"requests":{"storage":"20Gi"}}}}'` (StorageClass musí povolovat expanzi).

## 6. Síť, DNS a certifikát

| Položka | Hodnota |
|---|---|
| FQDN | `glpi.193.86.109.174.sslip.io` (testovací; v produkci vlastní doména, např. `glpi.<doména>`) |
| Ingress class | `nginx` |
| Certifikát | cert-manager, issuer `letsencrypt-prod`, Secret `glpi-conseq-tls` |
| Annotace | `nginx.ingress.kubernetes.io/proxy-body-size: 25m`, `nginx.ingress.kubernetes.io/affinity: cookie` (lepivost relace) |
| CoreDNS | `rewrite name regex (.*)\.193\.86\.109\.174\.sslip\.io ingress-nginx-controller.ingress-nginx.svc.cluster.local` |

**Přechod na produkční FQDN:**

1. Vytvořte DNS A záznam na IP ingressu (nebo na F5/WAF, pokud je před clusterem).
2. V bc-designeru změňte *Hostname* a nasaďte znovu; případně upravte `host` a `tls.hosts` v `ingress.yaml` a použijte `kubectl apply`.
3. V GLPI změňte *Nastavení → Obecné → URL aplikace* (`url_base`) na novou adresu. Do té doby GLPI generuje odkazy ve starých e-mailech se starým jménem.
4. Pokud používáte vlastní CA (např. `bc-ca-issuer`), distribuujte její certifikát klientům integrací.

Pokud je před clusterem reverzní proxy, musí předávat `X-Forwarded-Proto` a `X-Forwarded-For`.

## 7. Konfigurace GLPI

### 7.1 První nastavení po instalaci

1. **Entity:** *Administrace → Entity* – založte entitu Conseq a podřízené podle struktury organizace.
2. **Profily a uživatelé:** vytvořte skupiny a profily s minimálními právy, správcovský účet `glpi` použijte jen pro správu.
3. **Obecné nastavení:** *Nastavení → Obecné*: výchozí jazyk (čeština), formát data, `url_base`, politika hesel (*Zabezpečení*).
4. **Číselníky CMDB:** typy a modely zařízení, lokality, dodavatelé, stavy.

Nastavení z příkazové řádky (např. v automatizaci): `php bin/console config:set <klíč> <hodnota>`.

### 7.2 E-mail

*Nastavení → Oznámení* → *Nastavení e-mailu*: SMTP server, port, zabezpečení, přihlašovací údaje a odesílatel. Heslo se v databázi ukládá zašifrované klíčem `glpicrypt.key`. Odchozí e-maily odesílá plánovaná úloha *queuednotification* (vyžaduje cron, kapitola 8). Pro test: *Nastavení → Oznámení → Odeslat testovací e-mail*.

### 7.3 Přihlašování (LDAP, SSO)

- **LDAP / Active Directory:** *Nastavení → Autentizace → Adresáře LDAP*. Rozšíření `ldap` je v image. Synchronizaci uživatelů spustíte `php bin/console ldap:synchronize_users` (pravidelně např. z CronJobu, nebo automatickou akcí GLPI).
- **SSO přes OIDC:** podle verze jádra a nainstalovaných pluginů v *Nastavení → Autentizace* (⟦OVĚŘIT⟧ dostupnost ve vaší verzi GLPI 12.0.3, případně plugin pro OIDC). Pro Keycloak z bc-designeru: *client* typu confidential, *redirect URI* podle zobrazeného formuláře v GLPI, scope `openid profile email`. Pody musí umět přeložit i vystavitele (*issuer*), proto je důležité pravidlo v CoreDNS (kapitola 6). **⟦OVĚŘIT⟧** zda se SSO v cílovém prostředí používá; testovací realm v repozitáři (`.docker/keycloak`) je jen pro vývoj, jeho účty a tajemství v produkci nepoužívejte.

### 7.4 API GLPI (integrace s CONSEQ)

1. *Nastavení → Obecné → API*: povolte REST API a případně přihlášení pomocí externího tokenu.
2. Vytvořte **klienta API** (*Nastavení → Obecné → API → Klienti API*) s povoleným rozsahem IP adres (jen výstupní adresy CONSEQ / F5).
3. Pro servisní účet vygenerujte osobní API token (*Uživatel → Nastavení → Vzdálený přístup*). Token je tajný, ukládejte ho jen v bezpečném úložišti.
4. Servisní účet dostane **profil s minimálními právy**, jen potřebné entity a objekty, čtení/zápis odděleně.
5. Hlavička `Authorization` musí projít Apache (zajištěno v `glpi.conf`) i případným WAF.

Koncový bod: `https://<fqdn>/apirest.php` (starší REST API) a `https://<fqdn>/api.php` (API GLPI 12). Dokumentace: `apirest.md` v repozitáři. Architekturu toku CONSEQ → F5 WAF → GLPI popisuje *CONSEQ-GLPI-FLOWS.md*.

### 7.5 Pluginy

Pluginy se instalují přes *Nastavení → Marketplace* nebo kopírováním do `/var/www/glpi/plugins` (na PVC). Příkazy: `plugin:install`, `plugin:activate`, `plugin:list`. Plugin musí být kompatibilní s GLPI 12. Po aktualizaci GLPI ověřte kompatibilitu každého pluginu.

### 7.6 Bezpečnostní klíč

`config/glpicrypt.key` šifruje hesla uložená v GLPI (SMTP, LDAP, integrace). Bez něj jsou po obnově nečitelná. **Zálohujte ho zvlášť od databáze.** Rotace: `php bin/console security:change_key` (přešifruje data, před ní proveďte zálohu).

## 8. Plánované úlohy (cron)

Image neobsahuje démon `cron`. GLPI vyžaduje spouštění `front/cron.php` každou minutu. Doporučené řešení je CronJob se stejným image, stejným úložištěm a sítí:

```yaml
apiVersion: batch/v1
kind: CronJob
metadata: { name: glpi-cron, namespace: conseq }
spec:
  schedule: "* * * * *"
  concurrencyPolicy: Forbid
  successfulJobsHistoryLimit: 1
  failedJobsHistoryLimit: 3
  jobTemplate:
    spec:
      template:
        spec:
          restartPolicy: Never
          nodeSelector: { bc-role: app }
          securityContext: { fsGroup: 33 }
          imagePullSecrets: [ { name: glpi-conseq-pull } ]
          containers:
            - name: cron
              image: ghcr.io/romeo0012/glpi-conseq:<sha7>     # stejný tag jako Deployment
              command: ["php", "/var/www/glpi/front/cron.php"]
              volumeMounts:
                - { name: glpi-data, mountPath: /var/www/glpi/config, subPath: config }
                - { name: glpi-data, mountPath: /var/www/glpi/files,  subPath: files }
                - { name: glpi-data, mountPath: /var/www/glpi/plugins, subPath: plugins }
          volumes:
            - { name: glpi-data, persistentVolumeClaim: { claimName: glpi-data } }
```

Tag image v CronJobu aktualizujte při každém novém nasazení. V GLPI nastavte *Nastavení → Automatické akce* režim **CLI** (ne GLPI), aby úlohy neběžely i při otevření stránek. Kontrola: *Nastavení → Automatické akce* – sloupec „Poslední spuštění“.

## 9. Zdroje a výkon

Výchozí limity bc-designeru (`50m` / `64Mi`, limit `512Mi`) jsou pro GLPI s `memory_limit=256M` na hranici: při importu nebo hromadné akci hrozí `OOMKilled`. Doporučení pro start:

| Komponenta | requests | limits |
|---|---|---|
| glpi-conseq | `250m` / `512Mi` | paměť `1Gi` |
| mariadb | `250m` / `512Mi` (beze změny) | paměť `1Gi` (podle objemu dat až `2Gi`) |

```bash
kubectl -n conseq set resources deployment/glpi-conseq --requests=cpu=250m,memory=512Mi --limits=memory=1Gi
```

Tato změna se po dalším nasazení z bc-designeru může vrátit, ověřte ji. Zvažte, zda do bc-designeru přidat parametry zdrojů.

- **OPcache** je zapnutý (rozšíření nainstalováno); pro produkci doporučeno `opcache.memory_consumption=256`, `opcache.validate_timestamps=0` (vyžaduje restart při každém nasazení, v image neměnném je to bezpečné).
- **Databáze na NFS** je nejslabší místo výkonu. Pro produkci použijte blokové úložiště (RWO, např. CSI disk) pro `data-mariadb-0`.
- **Repliky:** více replik GLPI funguje díky RWX úložišti a lepivé relaci Ingressu. Zálohy, cron a instalace běží vždy na jedné instanci.

## 10. Zálohování a obnova

| Co | Jak | Kdy |
|---|---|---|
| Databáze | `kubectl -n conseq exec mariadb-0 -- sh -c 'mariadb-dump -uroot -p"$MARIADB_ROOT_PASSWORD" --single-transaction --routines glpi' \| gzip > glpi-$(date +%F).sql.gz` | denně, mimo cluster (S3) |
| Soubory (`glpi-data`) | Velero se zálohou svazků (file-system backup) nebo `tar` z podu | denně |
| `config/glpicrypt.key`, `config/config_db.php` | zašifrovaná kopie mimo cluster | při instalaci a po rotaci klíče |
| Objekty Kubernetes | Velero záloha namespace `conseq` (bc-designer, Kontinuita) | podle plánu Velero |

**Velero a svazky:** pro zálohu dat PVC musí být u podů anotace `backup.velero.io/backup-volumes: glpi-data` (u MariaDB `data`) a běžet node-agent. Konzistentní záloha databáze je spolehlivější logickým dumpem než snapshotem souborů za provozu.

**Obnova:** (1) namespace + Secrety, (2) MariaDB, (3) `gunzip -c glpi-YYYY-MM-DD.sql.gz \| kubectl -n conseq exec -i mariadb-0 -- sh -c 'mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" glpi'`, (4) obnova `glpi-data` včetně `glpicrypt.key`, (5) nasazení aplikace, (6) ověření podle kapitoly 4.12 instalační příručky. Obnova do DR clusteru viz blok *DR cluster* v bc-designeru (Kontinuita).

## 11. Monitoring a logy

- **Logy aplikace:** `kubectl -n conseq logs -l bc-app=glpi-conseq --tail=200` nebo záložka *Logy aplikace* v bc-designeru. Chyby PHP a přístupy Apache jsou na stdout/stderr; logy GLPI (`php-errors.log`, `sql-errors.log`) jsou v `files/_log` na PVC.
- **Stav:** bc-designer → *Stav v clusteru* (repliky, pody, události). Kontrola `php bin/console system:status`.
- **Kontrola databáze:** `php bin/console database:check_schema_integrity`, `database:is_up_to_date`.
- **Metriky a Elasticsearch:** pokud je v clusteru Metricbeat a Filebeat z bc-designeru, logy a metriky podů `conseq` se sbírají automaticky.

## 12. Bezpečnost: shrnutí

| Oblast | Stav | Doporučení |
|---|---|---|
| Běh kontejneru | `www-data`, bez root, bez `privileged` | ponechat; zvážit `readOnlyRootFilesystem` s emptyDir pro `/tmp` a `/var/run/apache2` |
| Tajné údaje | Secrety v clusteru, v repozitáři nejsou | šifrování etcd (encryption at rest), rotace hesel |
| Výchozí účty GLPI | změnit/deaktivovat po instalaci | kontrolovat v auditu |
| TLS | cert-manager, vynucené přesměrování na HTTPS ingress-nginx | HSTS na Ingressu (`nginx.ingress.kubernetes.io/hsts: "true"`) |
| Síť | bez NetworkPolicy | povolit do MariaDB jen pody `glpi-conseq` a cron, do aplikace jen z ingress-nginx |
| API | token + omezení IP klienta | F5 WAF, whitelist, minimální práva |
| Image | rozhodnutí o zveřejnění balíčku (soukromý = pull secret) | skenování image (Trivy) v pipeline, pravidelný rebuild kvůli aktualizacím základu |
| Zálohy | nejsou automatizované (⟦OVĚŘIT⟧) | viz kapitola 10 |

## 13. Související příkazy `bin/console`

`system:check_requirements`, `system:status`, `database:install`, `database:update`, `database:configure`, `database:enable_timezones`, `database:check_schema_integrity`, `database:is_up_to_date`, `maintenance:enable`, `maintenance:disable`, `config:set`, `cache:clear`, `security:change_key`, `user:create`, `user:reset_password`, `user:enable`, `user:disable`, `plugin:list`, `plugin:install`, `plugin:activate`, `ldap:synchronize_users`, `task:unlock`.

Spouští se v podu jako `kubectl -n conseq exec deploy/glpi-conseq -- php bin/console <příkaz>`.
