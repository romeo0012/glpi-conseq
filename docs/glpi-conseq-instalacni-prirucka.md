# GLPI Conseq (glpi-conseq): instalační příručka

Verze dokumentu 1.0 · 9. 12. 2026 · aplikace GLPI 12.0.3 (fork `romeo0012/glpi-conseq`) · cluster Kubernetes, namespace `conseq`

Příručka popisuje, jak aplikaci postavit, nasadit a nainstalovat od nuly. Vychází z obsahu repozitáře (`Dockerfile`, `docker/k8s/*.yaml`) a z nasazení přes bc-designer. Konfigurace a ladění jsou v dokumentu *glpi-conseq-konfiguracni-prirucka*, návrh na nízké úrovni v *glpi-conseq-LLD.xlsx*.

> Hodnoty označené **⟦OVĚŘIT⟧** jsem z repozitáře nemohl potvrdit (jde o stav běžícího clusteru). Před použitím je ověřte.
> Hesla, tokeny a klíče nikdy nevkládejte do repozitáře, do chatu ani do tiketů. V příručce jsou jen názvy Secretů.

## 1. Co se instaluje

| Součást | Popis |
|---|---|
| **glpi-conseq** | Webová aplikace GLPI (CMDB, Helpdesk) 12.0.3 v kontejneru PHP 8.3 + Apache. Poslouchá na portu 8080 jako uživatel `www-data` (bez root práv). |
| **mariadb** | Databáze GLPI: MariaDB 11.4, StatefulSet s jednou replikou, Service `mariadb:3306`. |
| **glpi-data** | Sdílené úložiště (PVC, RWX, `nfs`, 5 GiB) pro `config`, `files`, `plugins` a `marketplace`. |
| **Ingress** | `glpi.193.86.109.174.sslip.io`, ingress-nginx, certifikát z cert-manageru. |
| **Image** | `ghcr.io/romeo0012/glpi-conseq:<7 znaků commitu>`, sestavuje ho BuildKit Job v clusteru (namespace `bc-build`). |

Tok: uživatel → Ingress (TLS) → Service `glpi-conseq:80` → pod `glpi-conseq:8080` → Service `mariadb:3306` → pod `mariadb-0`.

## 2. Předpoklady

1. Kubernetes cluster s ingress-nginx, cert-manager (ClusterIssuer `letsencrypt-prod` nebo vlastní CA) a StorageClass `nfs` podporující `ReadWriteMany` i `ReadWriteOnce`.
2. Aspoň jeden uzel se štítkem `bc-role=app` (aplikační worker). Štítek založí bc-designer krokem *Aplikační workery*, ručně: `kubectl label node <uzel> bc-role=app`.
3. Z uzlů je dostupný `ghcr.io`, `registry-1.docker.io` (BuildKit, git, MariaDB) a `github.com`.
4. Veřejný DNS záznam nebo `sslip.io` jméno směřující na IP ingressu (`193.86.109.174`). Pro Let's Encrypt musí být z internetu dostupný port 80.
5. GitHub účet `romeo0012` a **klasický PAT** s právy `write:packages`, `read:packages` (u soukromého repozitáře i `repo`). Ověřte v bc-designeru tlačítkem **Zkontrolovat token**.
6. Pracovní stanice s `kubectl` a oprávněním správce v namespace `conseq` (kromě kroku 4.5, který mění `kube-system`).

## 3. Přehled postupu

1. Namespace a aplikační workery
2. Secret s hesly databáze
3. MariaDB
4. Úložiště `glpi-data`
5. CoreDNS (jen pokud pody potřebují oslovit `*.sslip.io` jména)
6. Sestavení image
7. Nasazení aplikace v bc-designeru
8. Připojení úložiště k Deploymentu
9. Ingress a certifikát
10. Instalace GLPI (databázové schéma)
11. Kroky po instalaci
12. Ověření

Pořadí je důležité: úložiště musí být připojené **před** instalací GLPI, jinak by se `config` (včetně šifrovacího klíče) ztratil při prvním restartu podu.

## 4. Postup

### 4.1 Namespace a aplikační workery

```bash
kubectl create namespace conseq
kubectl label namespace conseq bc-managed=true
kubectl get nodes -l bc-role=app
```

Poslední příkaz musí vypsat aspoň jeden uzel. Label `bc-managed=true` dovolí bc-designeru namespace při odebrání aplikace případně smazat.

### 4.2 Secret `mariadb-auth`

Secret se v repozitáři nenachází. Vytvořte ho jednou, hesla se vygenerují a nikam se nevypisují:

```bash
kubectl create secret generic mariadb-auth -n conseq \
  --from-literal=root-password="$(openssl rand -base64 24)" \
  --from-literal=password="$(openssl rand -base64 24)"
```

Klíče: `root-password` (uživatel `root`) a `password` (uživatel `glpi`). Zálohu hesel uložte do správce hesel organizace.

### 4.3 MariaDB

```bash
git clone https://github.com/romeo0012/glpi-conseq.git && cd glpi-conseq
kubectl apply -f docker/k8s/mariadb.yaml
kubectl -n conseq rollout status statefulset/mariadb --timeout=300s
kubectl -n conseq get pvc,pods -l app=mariadb
```

Očekáváno: `mariadb-0` je `Running 1/1`, PVC `data-mariadb-0` je `Bound` (10 GiB, `nfs`). Test spojení:

```bash
kubectl -n conseq exec mariadb-0 -- sh -c 'mariadb -uglpi -p"$MARIADB_PASSWORD" glpi -e "select version();"'
```

Pozor: databáze na NFS je pomalejší a méně spolehlivá než na blokovém úložišti. Pro produkci zvažte jiný StorageClass (viz konfigurační příručka, kapitola 9).

### 4.4 Úložiště `glpi-data`

```bash
kubectl apply -f docker/k8s/glpi-storage.yaml
kubectl -n conseq get pvc glpi-data
```

PVC musí být `Bound` (5 GiB, `ReadWriteMany`). Pokud zůstane `Pending`, StorageClass `nfs` neumí RWX nebo neběží provisioner (kapitola 7).

### 4.5 CoreDNS (volitelné)

Soubor `docker/k8s/coredns-fix.yaml` přidá do CoreDNS pravidlo, které jména `*.193.86.109.174.sslip.io` překládá uvnitř clusteru přímo na `ingress-nginx-controller`. Je to potřeba, když pody (např. cert-manager při self-checku nebo GLPI při OIDC přihlášení) volají veřejné jméno aplikace a z clusteru se na veřejnou IP nedostanou.

> **Upozornění:** soubor **celý nahrazuje** ConfigMap `coredns` v `kube-system`. Před použitím si uložte původní: `kubectl -n kube-system get cm coredns -o yaml > coredns.orig.yaml`. Pravidlo `rewrite` je přidané ke standardnímu Corefile. Upgrade clusteru (kubeadm) může ConfigMap vrátit do výchozího stavu, po upgradu ho zkontrolujte.

```bash
kubectl apply -f docker/k8s/coredns-fix.yaml
kubectl -n kube-system rollout restart deployment/coredns
kubectl -n conseq run dnstest --rm -it --restart=Never --image=busybox:1.36 -- nslookup glpi.193.86.109.174.sslip.io
```

Odpověď musí být cluster IP služby `ingress-nginx-controller`.

### 4.6 Sestavení image

V bc-designeru: záložka **Nasazení aplikace** → **Jen sestavit** (nebo **Sestavit a nasadit**). Build běží jako Job v namespace `bc-build` na aplikačním workeru, trvá obvykle 10 až 25 minut (composer, npm, kompilace překladů). Výsledek je image `ghcr.io/romeo0012/glpi-conseq:<sha7>`, jehož odkaz se po buildu vyplní do pole vedle **Jen nasadit image**.

Ruční ekvivalent (mimo bc-designer):

```bash
docker build -t ghcr.io/romeo0012/glpi-conseq:$(git rev-parse --short=7 HEAD) .
echo "$GHCR_PAT" | docker login ghcr.io -u romeo0012 --password-stdin
docker push ghcr.io/romeo0012/glpi-conseq:$(git rev-parse --short=7 HEAD)
```

### 4.7 Nasazení aplikace v bc-designeru

Vyplňte formulář aplikace takto:

| Pole | Hodnota |
|---|---|
| Název aplikace | `glpi-conseq` |
| Repozitář | `https://github.com/romeo0012/glpi-conseq` |
| Větev, tag nebo commit | `main` |
| Dockerfile / Kontext buildu | `Dockerfile` / `.` |
| Namespace | `conseq` |
| Port kontejneru | **`8080`** (Apache v image neposlouchá na 80) |
| Počet replik | `1` pro první instalaci, potom `2` (kapitola 7 konfigurační příručky) |
| Hostname | `glpi.193.86.109.174.sslip.io` (v produkci vlastní FQDN) |
| Certifikát | `Let's Encrypt` (`letsencrypt-prod`), nebo vlastní CA clusteru |
| Kontrola zdraví | `/` (GLPI odpovídá přesměrováním, readiness probe ho bere jako úspěch) |

V Konfiguraci musí být vyplněné **GitHub uživatel** `romeo0012` a **GitHub token**. Potom **Jen nasadit image** (image ze 4.6) nebo **Sestavit a nasadit**. Aplikace sama vytvoří Deployment, Service, Ingress a **pull secret** `glpi-conseq-pull` (nutný, dokud je balíček v ghcr.io soukromý).

Kontrola:

```bash
kubectl -n conseq get deploy,po,svc,ingress -l bc-app=glpi-conseq
kubectl -n conseq get deploy glpi-conseq -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'
```

Image musí začínat `ghcr.io/`. Pokud ne, použijte **Opravit přístup k image** nebo kapitolu 7.

### 4.8 Připojení úložiště k Deploymentu

```bash
kubectl patch deployment glpi-conseq -n conseq --patch-file docker/k8s/glpi-storage-patch.yaml
kubectl -n conseq rollout status deployment/glpi-conseq --timeout=300s
kubectl -n conseq exec deploy/glpi-conseq -- sh -c 'id; ls -ld /var/www/glpi/config /var/www/glpi/files; touch /var/www/glpi/config/.w && rm /var/www/glpi/config/.w && echo zapis-ok'
```

Očekáváno: `uid=33(www-data)`, výpis `zapis-ok`. Patch přidá `fsGroup: 33` a čtyři připojení `glpi-data` (`config`, `files`, `plugins`, `marketplace` jako `subPath`).

> Po každém dalším nasazení z bc-designeru ověřte, že Deployment má volume `glpi-data` stále připojený (`kubectl -n conseq get deploy glpi-conseq -o jsonpath='{.spec.template.spec.volumes}'`). Pokud ne, patch zopakujte.

### 4.9 Ingress a certifikát

bc-designer vytvoří Ingress `glpi-conseq` s hostname z formuláře. Repozitář obsahuje vlastní `docker/k8s/ingress.yaml` (stejné jméno Ingressu a Secretu `glpi-conseq-tls`) s doplňky pro GLPI: `proxy-body-size: 25m` (nahrávání příloh) a `affinity: cookie`. Použijte **jednu** variantu, aby se navzájem nepřepisovaly. Doporučená je ta z repozitáře:

```bash
kubectl apply -f docker/k8s/ingress.yaml
kubectl -n conseq get certificate,ingress
kubectl -n conseq wait --for=condition=Ready certificate/glpi-conseq-tls --timeout=300s
```

Certifikát musí být `READY=True`. Při problémech: `kubectl -n conseq describe certificate,certificaterequest,order,challenge`.

### 4.10 Instalace GLPI (databázové schéma)

**Varianta A, příkazová řádka (doporučeno).** Heslo se čte ze Secretu do proměnné a nezobrazuje se:

```bash
DBPASS=$(kubectl -n conseq get secret mariadb-auth -o jsonpath='{.data.password}' | base64 -d)
kubectl -n conseq exec deploy/glpi-conseq -- php bin/console database:install \
  --db-host=mariadb --db-port=3306 --db-name=glpi --db-user=glpi --db-password="$DBPASS" \
  --default-language=cs_CZ --no-interaction
unset DBPASS
```

**Varianta B, webový průvodce:** otevřete `https://glpi.193.86.109.174.sslip.io/`, zvolte jazyk, odsouhlaste licenci, *Instalovat* a v kroku databáze zadejte:

| Pole | Hodnota |
|---|---|
| SQL server (MariaDB nebo MySQL) | `mariadb` |
| Uživatel SQL | `glpi` |
| Heslo SQL | hodnota klíče `password` ze Secretu `mariadb-auth` |
| Databáze | `glpi` (existující) |

Instalace vytvoří schéma (`glpi_*` tabulky), soubor `config/config_db.php` a šifrovací klíč `config/glpicrypt.key` (oba na `glpi-data`).

### 4.11 Kroky po instalaci

1. **Výchozí účty.** GLPI po instalaci obsahuje účty `glpi`, `tech`, `normal`, `post-only` s výchozími hesly. Hned změňte heslo `glpi` (Administrace → Uživatelé), ostatní účty deaktivujte nebo smažte.
2. **Záloha klíče.** Uložte `config/glpicrypt.key` a `config/config_db.php` bezpečně mimo cluster (bez nich nejdou dešifrovat uložená hesla integrací):
   ```bash
   kubectl -n conseq exec deploy/glpi-conseq -- tar -C /var/www/glpi -cz config | gpg -c > glpi-config-$(date +%F).tgz.gpg
   ```
3. **Časová pásma.** Povolení vyžaduje jednorázově právo čtení na `mysql.time_zone_name`:
   ```bash
   kubectl -n conseq exec mariadb-0 -- sh -c 'mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" -e "GRANT SELECT ON mysql.time_zone_name TO \"glpi\"@\"%\"; FLUSH PRIVILEGES;"'
   kubectl -n conseq exec deploy/glpi-conseq -- php bin/console database:enable_timezones
   ```
4. **Plánované úlohy (cron).** Image neobsahuje cron. Nasaďte Kubernetes CronJob podle konfigurační příručky, kapitola 8, jinak GLPI nezpracovává e-maily, notifikace ani automatické akce.
5. **Zrušte první uživatelský přístup přes sslip.io**, jakmile bude k dispozici produkční FQDN (konfigurační příručka, kapitola 6).

### 4.12 Ověření

| # | Kontrola | Očekávaný výsledek |
|---|---|---|
| 1 | `kubectl -n conseq get po` | `glpi-conseq-*` a `mariadb-0` jsou `Running`, READY `1/1` |
| 2 | `curl -sI https://<fqdn>/` | `HTTP/2 200` nebo `302` na `/front/login.php`, platný certifikát |
| 3 | Přihlášení do webového rozhraní | úspěšné, dashboard se načte |
| 4 | `kubectl -n conseq exec deploy/glpi-conseq -- php bin/console system:check_requirements` | všechny požadavky splněny |
| 5 | `kubectl -n conseq exec deploy/glpi-conseq -- php bin/console database:check_schema_integrity` | bez rozdílů |
| 6 | Nahrání přílohy ~20 MB | úspěšné (limit 20 MB v PHP, 25 MB na Ingressu) |
| 7 | `kubectl -n conseq delete pod -l bc-app=glpi-conseq` | po restartu zůstane aplikace nainstalovaná (config na PVC) |
| 8 | Stav v bc-designeru → **Obnovit stav** | repliky připravené, pody jen na aplikačních workerech |

## 5. Aktualizace

1. Aktualizujte fork (merge z `glpi-project/glpi`, větev `12.0/bugfixes`) a pushněte do `main`.
2. V bc-designeru **Sestavit a nasadit** (nebo **Jen sestavit** a pak **Jen nasadit image**). Nasazení je rolling update (`maxUnavailable: 0`).
3. Po nasazení nového image spusťte migraci schématu:
   ```bash
   kubectl -n conseq exec deploy/glpi-conseq -- php bin/console maintenance:enable
   kubectl -n conseq exec deploy/glpi-conseq -- php bin/console database:update --no-interaction
   kubectl -n conseq exec deploy/glpi-conseq -- php bin/console maintenance:disable
   ```
4. Před aktualizací vždy proveďte zálohu (konfigurační příručka, kapitola 10). Návrat na předchozí verzi image schéma **nevrací**, proto zálohu databáze berte jako nutnost.

## 6. Odinstalace

```bash
kubectl -n conseq delete ingress,deployment,service -l bc-app=glpi-conseq     # nebo "Odstranit z clusteru" v bc-designeru
kubectl -n conseq delete statefulset mariadb; kubectl -n conseq delete svc mariadb
kubectl -n conseq delete pvc glpi-data data-mariadb-0                          # NEVRATNĚ smaže data
kubectl -n conseq delete secret mariadb-auth glpi-conseq-pull
kubectl delete namespace conseq
```

Image v ghcr.io zůstává, smazat ho lze v *GitHub → Packages → glpi-conseq*.

## 7. Řešení problémů

| Příznak | Příčina | Řešení |
|---|---|---|
| `ImagePullBackOff`, `pull access denied … insufficient_scope` | Image v Deploymentu bez `ghcr.io/` (kubelet hledá na Docker Hubu) nebo chybí pull secret | V bc-designeru **Opravit přístup k image** nebo **Jen nasadit image** s `ghcr.io/romeo0012/glpi-conseq:<sha7>`. Token musí patřit vlastníkovi balíčku a mít `read:packages`. |
| Build skončí `denied` / `unauthorized` | Token bez `write:packages`, nebo `GitHub uživatel` v konfiguraci není vlastníkem tokenu | **Zkontrolovat token** v Konfiguraci. Image se ukládá pod uživatele z konfigurace. |
| Build selže na `composer install` (timeout z codeberg.org) | Výpadek stahování | Dockerfile opakuje pokus 5×. Build spusťte znovu. |
| PVC `glpi-data` `Pending` | StorageClass `nfs` neexistuje nebo nepodporuje RWX | `kubectl get sc`, `kubectl describe pvc glpi-data -n conseq`, opravit provisioner. |
| Pod `CrashLoopBackOff`, v logu `Permission denied` na `config` nebo `files` | Chybí `fsGroup: 33` | Zopakujte krok 4.8. |
| Průvodce po restartu podu začíná znovu | Úložiště nebylo připojené při instalaci | Připojte `glpi-data` (4.8), smažte databázi `glpi` a instalaci opakujte. |
| `413 Request Entity Too Large` při nahrávání | Chybí `proxy-body-size` | Použijte `docker/k8s/ingress.yaml` (25m). |
| `SQLSTATE[HY000] [2002]` nebo `Connection refused` | MariaDB ještě neběží, nebo špatný host | Host je `mariadb`; `kubectl -n conseq get po mariadb-0`. |
| Certifikát `False`, challenge `pending` | Z internetu není dostupný port 80, nebo limit Let's Encrypt pro `sslip.io` | `kubectl -n conseq describe challenge`; zvažte vlastní CA nebo vlastní doménu. |
| Pody z clusteru se nepřipojí na `*.sslip.io` | Chybí rewrite v CoreDNS | Krok 4.5. |
| Po dalším nasazení se změnil issuer nebo annotace Ingressu | bc-designer a `ingress.yaml` upravují stejný Ingress | Používejte jeden zdroj pravdy (4.9). |
