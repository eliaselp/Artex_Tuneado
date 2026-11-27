# Acceso exclusivo por VPN (Shadow-Tunel)

Esta guía explica cómo queda expuesto **Artex_Tuneado** (ScopeWeaver) cuando se instala con
`scopeweaver/install.sh`: la aplicación y SSH solo responden a dispositivos conectados a la VPN
WireGuard de [Shadow-Tunel](https://github.com/eliaselp/Shadow-Tunel), en `10.20.30.1`.

> **Importante:** `install.sh` **no instala la VPN**. Instala y aplica las políticas de host
> (nftables + sshd) y asume que Shadow-Tunel ya está desplegado y activo. Si la VPN no está
> instalada, el instalador aborta antes de exponer nada.

---

## 1. Arquitectura

```text
                 Internet
                    │
                    │  Solo UDP/51820 (WireGuard)
                    ▼
        ┌───────────────────────────────┐
        │ VPS                           │
        │                               │
        │  wg0  10.20.30.1/24           │
        │   ├── TCP/22   SSH            │
        │   ├── TCP/80   ScopeWeaver    │
        │   ├── TCP/443  (reservado TLS)│
        │   └── UDP/53   DNS (AdGuard)  │
        │                               │
        │  Todo lo demás: DROP          │
        └───────────────────────────────┘
                    ▲
                    │  Túnel cifrado
        ┌───────────┴───────────┐
        │ Clienta VPN           │
        │ 10.20.30.2, .3, …     │
        └───────────────────────┘
```

Desde Internet, un escaneo de puertos no encuentra servicios TCP: la política de entrada es
`drop` por defecto. El único paquete que puede entrar es el handshake UDP de WireGuard, que no
responde a sondas no autenticadas (los escáneres suelen mostrarlo como `open|filtered`, no como
un servicio con banner).

Dentro del VPS, la app solo publica **TCP/80 en `10.20.30.1`**. Los servicios auxiliares quedan en
redes Docker sin puertos de host:

| Red | Servicios | Acceso |
|---|---|---|
| `db` (`internal: true`) | `postgres` + `scopeweaver` | Solo la app; sin salida a Internet |
| `llm` (bridge) | `ollama` + `scopeweaver` | Solo la app; sin puerto de host |
| `egress` (bridge) | `scopeweaver` | Salida a Internet y host-gateway |

`8787` y `8788` no se publican: viven dentro del contenedor. `5432` y `11434` tampoco se publican.

---

## 2. Requisitos

- VPS Linux con systemd (Debian/Ubuntu recomendado).
- `nftables` (el instalador lo instala si falta).
- Shadow-Tunel desplegado con:
  - IP del servidor dentro del túnel: `10.20.30.1`
  - Subred de clientes: `10.20.30.0/24`
  - Interfaz WireGuard: normalmente `wg0`
- Acceso a la **consola del VPS** (fuera de banda). Es la vía de recuperación si la VPN falla:
  la política es estricta y no reabre SSH al exterior.
- Docker + Docker Compose (opción 1) o Go 1.26 + Node 22 (opción 2).

---

## 3. Instalar la VPN primero (no lo hace este proyecto)

```bash
git clone https://github.com/eliaselp/Shadow-Tunel.git
cd Shadow-Tunel
bash setup-server.sh --subnet 10.20.30.0/24 --ssh
```

Notas:

- `--subnet 10.20.30.0/24` fija la subred que espera `install.sh`. Si ya tienes Shadow-Tunel con
  otra subred (por ejemplo, la predeterminada `10.66.66.0/24`), **no cambies la VPN**: ejecuta el
  instalador con `ARTEX_VPN_IP` y `ARTEX_VPN_CIDR` ajustados a tu red actual.
- `--ssh` de Shadow-Tunel ya cierra SSH al exterior. Artex_Tuneado añade una segunda capa
  independiente (nftables + `ListenAddress`). Si ambas están activas, gana la más estricta.
- La red de seguridad `--ssh-guard` de Shadow-Tunel **no puede reabrir** SSH mientras la política
  de Artex_Tuneado esté cargada. Para recuperar el acceso, usa la consola del VPS y sigue la
  sección de rollback.
- Verifica que la VPN está arriba antes de continuar:

```bash
ip -4 addr show wg0
wg show
```

Debe aparecer `inet 10.20.30.1/24`.

---

## 4. Instalar Artex_Tuneado

```bash
git clone https://github.com/eliaselp/Artex_Tuneado.git
cd Artex_Tuneado/scopeweaver
sudo -E SCOPEWEAVER_LANGUAGE=es ./install.sh
```

Elige:

1. **Todo en Docker** (recomendado): publica `10.20.30.1:80 → contenedor:8787`.
2. **Ejecución local** (`go build`): la app escucha en `10.20.30.1:8787` y nftables redirige
   `10.20.30.1:80 → 8787`.

El instalador, antes de arrancar la aplicación:

1. Detecta la interfaz VPN que tiene `10.20.30.1` y el puerto UDP de WireGuard
   (`wg show` o `/etc/wireguard/*.conf`; si no puede, usa `51820`).
2. Instala `/usr/local/sbin/artex-vpn-only` y `artex-vpn-only.service`.
3. Aplica la tabla nftables `inet artex_vpn_only` con política `drop` por defecto.
4. Restringe SSH a `10.20.30.1`:
   - `/etc/ssh/sshd_config.d/99-artex-vpn-only.conf` (`ListenAddress`).
   - Si Ubuntu usa `ssh.socket`, añade
     `/etc/systemd/system/ssh.socket.d/99-artex-vpn-only.conf` con
     `ListenStream=10.20.30.1:22`.
   - Valida con `sshd -t` antes de recargar.
5. Habilita el servicio al arranque (`WantedBy=sysinit.target`, antes de `network.target`).
6. Arranca la aplicación.

Si algo falla en la política, el instalador **aborta** en lugar de continuar con los puertos
expuestos.

### Variables de configuración

| Variable | Por defecto | Descripción |
|---|---|---|
| `ARTEX_VPN_IP` | `10.20.30.1` | IP del servidor dentro de la VPN |
| `ARTEX_VPN_CIDR` | `10.20.30.0/24` | Subred de clientes VPN |
| `ARTEX_VPN_IFACE` | autodetectada | Interfaz WireGuard (normalmente `wg0`) |
| `ARTEX_VPN_PORT` | autodetectado / `51820` | Puerto UDP de WireGuard |
| `ARTEX_SSH_PORT` | `22` | Puerto SSH permitido desde la VPN |
| `ARTEX_HTTP_PORT` | `80` | Puerto HTTP en la IP VPN |
| `ARTEX_APP_PORT` | `8787` | Puerto interno de la aplicación |
| `ARTEX_VPN_ONLY` | `1` | `0` desactiva la política (solo pruebas aisladas) |
| `ARTEX_VPN_ALLOW_MISSING` | `0` | `1` permite instalar sin la VPN (inseguro) |
| `ARTEX_VPN_DRY_RUN` | `0` | Genera la configuración sin aplicarla |

Ejemplo con una VPN en otra subred:

```bash
sudo ARTEX_VPN_IP=10.66.66.1 ARTEX_VPN_CIDR=10.66.66.0/24 ./install.sh
```

Si cambias `ARTEX_SSH_PORT`, asegúrate de que `sshd` también escucha en ese puerto
(`Port` en `sshd_config`, o el socket de systemd). Por defecto es 22.

---

## 5. Qué hace exactamente la política

El script instalado, `/usr/local/sbin/artex-vpn-only`, crea esta tabla (resumida):

```nft
table inet artex_vpn_only {
  chain input {
    type filter hook input priority 0; policy drop;
    iifname "lo" accept
    ct state established,related accept
    ct state invalid drop
    iifname "docker0" tcp dport 11434 accept
    iifname "br-*" tcp dport 11434 accept
    iifname "wg0" ip saddr 10.20.30.0/24 tcp dport 22 accept
    iifname "wg0" ip saddr 10.20.30.0/24 tcp dport 80 accept
    iifname "wg0" ip saddr 10.20.30.0/24 tcp dport 443 accept
    iifname "wg0" ip saddr 10.20.30.0/24 udp dport 53 accept
    iifname "wg0" ip saddr 10.20.30.0/24 tcp dport 53 accept
    iifname "wg0" ip saddr 10.20.30.0/24 ip protocol icmp accept
    udp dport 51820 accept          # handshake WireGuard
    udp sport 67 udp dport 68 accept # cliente DHCPv4
    udp sport 547 udp dport 546 accept # cliente DHCPv6
    icmpv6 type { nd-router-advert, nd-neighbor-solicit, nd-neighbor-advert } accept
  }
}
```

- **Todo** lo que no coincida se descarta. Esto incluye SSH desde la IP pública, HTTP desde la IP
  pública, PostgreSQL, el proxy 8788 y cualquier otro servicio del host.
- Los contenedores solo pueden alcanzar **Ollama en el host** (`11434`) a través de `docker0`/`br-*`.
  No pueden alcanzar SSH, HTTP/8787 del host, PostgreSQL ni otros servicios. El tráfico entre
  contenedores (app ↔ PostgreSQL, app ↔ Ollama) va por redes Docker internas, no por la cadena de
  entrada del host.
- En modo **local**, se añade una tabla NAT:

```nft
table inet artex_vpn_nat {
  chain prerouting {
    type nat hook prerouting priority -100; policy accept;
    ip daddr 10.20.30.1 tcp dport 80 ct mark set 0x41525458 redirect to :8787
  }
}
```

  La marca de conntrack permite aceptar el tráfico redirigido desde 80 y, a la vez, bloquear el
  acceso directo al puerto 8787 desde la VPN.

- En modo **Docker**, no se usa NAT: Compose publica `10.20.30.1:80:8787` directamente. El puerto
  8787 no se publica en ninguna interfaz.

### Aislamiento de contenedores

`docker-compose.yml` define tres redes separadas:

| Red | Servicios conectados | Salida | Puertos de host |
|---|---|---|---|
| `db` (`internal: true`) | `postgres`, `scopeweaver` | No | Ninguno |
| `llm` (bridge) | `ollama`, `scopeweaver` | Sí (descarga de modelos) | Ninguno |
| `egress` (bridge) | `scopeweaver` | Sí (APIs LLM, escaneos) | Ninguno |

- **PostgreSQL solo está en `db`**: no tiene puerto de host, no tiene salida a Internet y ningún
  otro contenedor está en esa red. Solo `scopeweaver` puede alcanzarlo.
- **Ollama solo está en `llm`**: comparte red únicamente con `scopeweaver`; no publica `11434`.
- **`egress` solo contiene `scopeweaver`**: se usa para salida a Internet y `host.docker.internal`.
- El proxy interno `8788` y el puerto `8787` viven dentro del contenedor; no se publican.
- `install.sh` ejecuta `docker compose config` y **aborta** si detecta un puerto fuera de
  `10.20.30.1` o un `network_mode: host`.
- En modo **local** (la app corre en el host), PostgreSQL se publica solo en `127.0.0.1:5432` y se
  conecta a una red Docker dedicada, pero el aislamiento es menor que en modo Docker. Para
  producción se recomienda **① Todo en Docker**.

### Secretos y permisos

- `.env`: modo `600`, propiedad del usuario que invoca el instalador (si se usa `sudo`).
- `config.json` (modo local): modo `600`.
- `data/`: modo `700`; contiene `jwt.key`, SQLite y transcripciones.
- `.env` **no** se monta en el contenedor: Compose inyecta solo las variables necesarias.
- La contraseña de PostgreSQL se pasa a `docker run` mediante un `--env-file` temporal `600`, no
  en la línea de comandos.
- El host, `root` y el grupo `docker` pueden inspeccionar las variables del contenedor
  (`docker inspect`). El aislamiento protege frente a otros servicios/usuarios sin privilegios, no
  frente a root. Trata el host como parte de la zona de confianza.
- Los archivos que crea el contenedor dentro de `data/` pertenecen a `root` (el contenedor corre
  como root). Para copias de seguridad o edición, usa `sudo`; el directorio sigue en `700`.

### Persistencia

`artex-vpn-only.service` es un servicio `oneshot` que se ejecuta al arranque, antes de
`network.target` y después de `nftables.service`, y vuelve a aplicar las reglas. No depende de que
el instalador se ejecute de nuevo tras un reinicio.

> Si recargas las reglas del sistema (`sudo systemctl reload nftables`) y tu
> `/etc/nftables.conf` hace `flush ruleset`, la tabla de Artex_Tuneado se borra. Reaplica con
> `sudo systemctl restart artex-vpn-only`.

### ufw y firewalld

- Si **ufw** está activo, `install.sh` añade reglas para permitir desde `10.20.30.0/24` a los
  puertos 22, 80, 443 y 53, el UDP de WireGuard, y desde `172.16.0.0/12` a `11434` (Ollama del host
  desde contenedores). No cambia la política por defecto ni recarga ufw: los `ufw allow` se aplican
  al instante.

> Si cambiaste el pool de direcciones de Docker (por ejemplo, a `10.0.0.0/8`), ajusta la regla
> `ufw allow from 172.16.0.0/12 to any port 11434 proto tcp` al rango que uses. La regla nftables
> `iifname "br-*" tcp dport 11434` sigue aplicando con independencia del rango.
- Si **firewalld** está activo, el instalador solo avisa. Añade las reglas equivalentes para la
  subred VPN; la tabla nftables de Artex_Tuneado ya está aplicada, pero firewalld podría bloquear
  el tráfico antes de llegar a ella.

```bash
systemctl status artex-vpn-only
systemctl is-enabled artex-vpn-only
sudo nft list table inet artex_vpn_only
```

---

## 6. Verificación

En el VPS:

```bash
sudo /usr/local/sbin/artex-vpn-only status
sudo nft list ruleset | sed -n '/artex/,/}/p'
ss -lntup | grep -E ':(22|80|8787)\b'
docker ps --format 'table {{.Names}}\t{{.Ports}}'
curl -I http://10.20.30.1/
```

Esperado:

- `ss` muestra `10.20.30.1:22` (o `0.0.0.0:22` con socket activation, pero el firewall solo permite
  la VPN) y `10.20.30.1:80` (Docker) o `10.20.30.1:8787` (local).
- `8788`, `5432` y `11434` **no** aparecen en el host.
- `docker ps` muestra solo `scopeweaver` con `10.20.30.1:80->8787/tcp`; `postgres` y `ollama` no
  muestran puertos.
- No hay ningún `0.0.0.0:8787`.

Comprobación de redes y puertos de Compose:

```bash
cd Artex_Tuneado/scopeweaver
docker compose config --format json | python3 -c '
import json,sys
d=json.load(sys.stdin)
for n,s in (d.get("services") or {}).items():
    print(n, "ports=", s.get("ports"), "networks=", list((s.get("networks") or {}).keys()))
'
```

`scopeweaver` debe ser el único con `ports`; `postgres` y `ollama` deben mostrar `ports= None`.

Desde un dispositivo conectado a la VPN:

```bash
nmap -Pn -p 22,80,443,8787 10.20.30.1
curl -I http://10.20.30.1/
ssh usuario@10.20.30.1
```

Esperado: `22`, `80` y `443` abiertos; `8787` cerrado/filtrado.

Desde Internet (otra red, sin VPN):

```bash
nmap -Pn -p 22,80,443,8787 <IP_PUBLICA_DEL_VPS>
```

Esperado: todos cerrados/filtrados. El único puerto potencialmente visible es `UDP/51820`
(WireGuard), que no responde sin una clave válida.

---

## 7. Reaplicar, inspeccionar o quitar la política

Sin reinstalar la aplicación:

```bash
# Reaplicar (modo Docker; usa ARTEX_VPN_MODE=local si instalaste local)
sudo ARTEX_VPN_MODE=docker ./install.sh --vpn-only-apply

# Ver el estado y las reglas
sudo ./install.sh --vpn-only-status

# Quitar SOLO el cortafuegos (el drop-in de SSH permanece)
sudo ./install.sh --vpn-only-remove
```

Para generar la configuración sin aplicarla (útil para revisión o CI):

```bash
./install.sh --vpn-only-dry-run
# deja el script en /tmp/artex-vpn-only-dry-run/artex-vpn-only
```

---

## 8. Rollback completo

Hazlo desde la consola del VPS o con la VPN activa. Al quitar la política, los puertos vuelven a
depender de la configuración de la aplicación y de `sshd`; revisa ambos antes de exponer el host.

```bash
sudo systemctl disable --now artex-vpn-only.service
sudo /usr/local/sbin/artex-vpn-only remove
sudo rm -f /usr/local/sbin/artex-vpn-only
sudo rm -f /etc/systemd/system/artex-vpn-only.service
sudo rm -f /etc/ssh/sshd_config.d/99-artex-vpn-only.conf
sudo rm -f /etc/systemd/system/ssh.socket.d/99-artex-vpn-only.conf
sudo systemctl daemon-reload
sudo systemctl restart ssh
```

Si `ufw` está activo, elimina también las reglas añadidas:

```bash
sudo ufw delete allow from 10.20.30.0/24 to any port 22 proto tcp
sudo ufw delete allow from 10.20.30.0/24 to any port 80 proto tcp
sudo ufw delete allow from 10.20.30.0/24 to any port 443 proto tcp
sudo ufw delete allow from 10.20.30.0/24 to any port 53 proto udp
sudo ufw delete allow from 10.20.30.0/24 to any port 53 proto tcp
sudo ufw delete allow from 172.16.0.0/12 to any port 11434 proto tcp
sudo ufw delete allow 51820/udp
```

Si además quieres volver a publicar la app en todas las interfaces (no recomendado), edita
`docker-compose.yml` y cambia el puerto a `8787:8787`, o ejecuta `start.sh` con
`ARTEX_LISTEN_ADDR=0.0.0.0:8787`. No lo hagas en un servidor con IP pública.

---

## 9. Problemas frecuentes

### «No interface has the IP 10.20.30.1»

La VPN no está arriba o usa otra subred:

```bash
ip -4 addr show
wg show
```

Opciones:

- Arranca Shadow-Tunel: `systemctl status shadow-tunel wg-quick@wg0`.
- Reinstala la VPN con `--subnet 10.20.30.0/24`.
- O ajusta `ARTEX_VPN_IP` / `ARTEX_VPN_CIDR` / `ARTEX_VPN_IFACE` al valor real.

### La app no arranca en Docker: «cannot assign requested address»

Docker intenta publicar en `10.20.30.1:80` antes de que exista la interfaz. Arranca la VPN primero:

```bash
sudo systemctl start wg-quick@wg0   # o shadow-tunel
cd Artex_Tuneado/scopeweaver
docker compose up -d
```

El contenedor tiene `restart: unless-stopped`, así que también reintenta solo.

### Puerto 80 no responde desde la VPN

```bash
sudo systemctl status artex-vpn-only
sudo nft list table inet artex_vpn_only
docker compose ps
docker compose logs -f scopeweaver
```

Si usas ufw + Docker, comprueba que ufw no esté bloqueando el tráfico reenviado:

```bash
sudo ufw status verbose
```

Docker suele insertar sus propias reglas FORWARD, pero algunas configuraciones de ufw las bloquean.
En ese caso, permite el puerto 80 desde la subred VPN también en la cadena de reenvío o usa el modo
local (`ARTEX_VPN_MODE=local`), que redirige a `10.20.30.1:8787` sin depender de Docker.

En modo local, comprueba que la app escucha en `10.20.30.1:8787`:

```bash
ss -lntp | grep 8787
```

### SSH no responde

Es el comportamiento esperado si no estás en la VPN. Si estás en la VPN y falla:

```bash
sudo systemctl status ssh ssh.socket
sudo sshd -t
sudo journalctl -u ssh -n 50
```

Si te has quedado fuera, usa la consola del VPS y aplica el rollback de la sección 8.

### El cortafuegos bloquea un servicio que sí necesito

La política es deliberadamente restrictiva. Añade una regla explícita en
`/usr/local/sbin/artex-vpn-only` (o en un drop-in propio) y reaplica:

```bash
sudo systemctl restart artex-vpn-only
```

No abras puertos en la interfaz pública; hazlo siempre sobre `iifname "wg0"` y
`ip saddr 10.20.30.0/24`.

---

## 10. Notas de seguridad

- La VPN es una capa de acceso, no un sustituto de la autenticación de ScopeWeaver. Mantén la
  contraseña de administrador, los tokens de LLM y las actualizaciones al día.
- Los contenedores solo pueden alcanzar **Ollama en el host** (`11434`) por `docker0`/`br-*`; no
  tienen acceso a SSH, HTTP del host, PostgreSQL ni a otros servicios. Si no usas Ollama del host,
  elimina esas dos reglas del script y reaplica la política.
- La base de datos no se publica y solo comparte red con `scopeweaver` (`db`, `internal: true`).
  `ollama` solo comparte la red `llm` con `scopeweaver`. El proxy `8788` no se publica.
- `.env` y `config.json` quedan en `600`; `data/` en `700`. El host y root/Docker son de confianza:
  `docker inspect` puede mostrar variables de entorno, pero otros servicios y usuarios sin
  privilegios no pueden leer los archivos ni alcanzar la base de datos.
- HTTP viaja cifrado dentro del túnel WireGuard. Si quieres TLS extremo a extremo, publica 443
  con un certificado y mantén 80 solo para la redirección interna.
- El puerto UDP de WireGuard debe seguir siendo alcanzable desde Internet; sin él no hay túnel.
  WireGuard no responde a paquetes no autenticados, por lo que no expone un servicio identificable.
- No ejecutes `ARTEX_VPN_ONLY=0` ni `ARTEX_VPN_ALLOW_MISSING=1` en producción.
- Revisa los logs y actualiza el sistema operativo, Docker y la aplicación periódicamente.
- No commitees `.env`, `config.json`, `data/`, `jwt.key` ni claves. El `.gitignore` del repositorio
  ya los excluye.

---

## 11. Referencias

- [Shadow-Tunel](https://github.com/eliaselp/Shadow-Tunel) — VPN WireGuard + AdGuard Home.
- [ScopeWeaver](https://github.com/cskwork/scopeweaver) — proyecto upstream.
- [ARTEX](https://github.com/Autumn-27/ARTEX) — proyecto original.
- [`README.md`](../README.md) — resumen del repositorio.
