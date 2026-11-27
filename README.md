# Artex_Tuneado

Despliegue endurecido de [ScopeWeaver](https://github.com/cskwork/scopeweaver) (derivado de
[ARTEX](https://github.com/Autumn-27/ARTEX)) para que la aplicación y SSH sean accesibles **solo
desde la VPN WireGuard** de [Shadow-Tunel](https://github.com/eliaselp/Shadow-Tunel), en
`10.20.30.1`.

> **La VPN no se instala con este proyecto.** `install.sh` aplica las políticas de host
> (nftables + sshd) y asume que Shadow-Tunel ya está desplegado. Guía paso a paso:
> [`docs/ACCESO-SOLO-VPN.md`](docs/ACCESO-SOLO-VPN.md).

---

## Modelo de seguridad

| Puerto | Interfaz | Acceso |
|---|---|---|
| UDP 51820 | pública | Solo handshake WireGuard (Shadow-Tunel) |
| TCP 22 | 10.20.30.1 | Solo clientes VPN (`10.20.30.0/24`) |
| TCP 80 | 10.20.30.1 | Solo clientes VPN; sirve la aplicación |
| TCP 443 | 10.20.30.1 | Solo clientes VPN (reservado para TLS) |
| TCP/UDP 53 | 10.20.30.1 | Solo clientes VPN (DNS de AdGuard) |
| TCP 8787 | 10.20.30.1 | **Cerrado**: la app solo se sirve por 80 |
| TCP 8788 | 127.0.0.1 | Solo loopback (proxy interno) |
| TCP 5432 | 127.0.0.1 / red Docker | No expuesto |

- `nftables` con política `drop` por defecto en la cadena de entrada.
- Solo se aceptan conexiones establecidas/relacionadas, loopback, puentes Docker, la subred VPN y
  el puerto UDP de WireGuard.
- SSH se restringe por cortafuegos **y** por `sshd` (`ListenAddress 10.20.30.1`), incluida la
  activación por socket de systemd (`ssh.socket`).
- El cortafuegos se reaplica al arranque con `artex-vpn-only.service`.
- Sin claves ni credenciales en el repositorio: `.env`, `config.json`, `data/` y `jwt.key` están
  ignorados por Git.

---

## Contenido

```text
Artex_Tuneado/
├── scopeweaver/                 # código fuente (Go + Next.js)
│   ├── install.sh               # instala la app y aplica la política VPN-only
│   ├── docker-compose.yml       # publica 80 solo en 10.20.30.1
│   ├── start.sh                 # bind por defecto a 10.20.30.1:8787
│   └── ...
├── docs/
│   └── ACCESO-SOLO-VPN.md       # guía completa de despliegue, verificación y rollback
├── LICENSE                      # AGPL-3.0 (copia de scopeweaver/LICENSE)
├── .gitignore
└── README.md
```

---

## Requisitos

- VPS Linux con systemd (Debian/Ubuntu recomendado).
- [Shadow-Tunel](https://github.com/eliaselp/Shadow-Tunel) desplegado y activo, con subred
  `10.20.30.0/24` e IP del servidor `10.20.30.1`.
- Docker + Docker Compose (opción 1) o Go 1.26 + Node 22 (opción 2).
- Acceso a la consola del VPS (fuera de banda) para el primer despliegue y como recuperación.

---

## Instalación rápida

### 1. VPN (una sola vez)

```bash
git clone https://github.com/eliaselp/Shadow-Tunel.git
cd Shadow-Tunel
bash setup-server.sh --subnet 10.20.30.0/24 --ssh
```

`--ssh` de Shadow-Tunel ya cierra SSH al exterior; este proyecto añade una segunda capa
independiente (nftables + sshd). Si ya tienes la VPN con otra subred, no la cambies: ajusta
`ARTEX_VPN_IP` y `ARTEX_VPN_CIDR` al instalar.

### 2. Aplicación

```bash
git clone https://github.com/eliaselp/Artex_Tuneado.git
cd Artex_Tuneado/scopeweaver
sudo -E SCOPEWEAVER_LANGUAGE=es ./install.sh
```

Elige **1) Todo en Docker** (recomendado) o **2) Ejecución local**. El instalador:

1. Detecta la interfaz VPN (`10.20.30.1`) y el puerto WireGuard.
2. Instala `/usr/local/sbin/artex-vpn-only` y `artex-vpn-only.service`.
3. Aplica la política `default drop` y publica HTTP en `10.20.30.1:80`.
4. Restringe SSH a `10.20.30.1`.
5. Arranca la aplicación.

Abre `http://10.20.30.1` desde un dispositivo conectado a la VPN.

### 3. Verificación

```bash
sudo /usr/local/sbin/artex-vpn-only status
ss -lntup | grep -E ':(22|80|8787|8788)\b'

# Desde la VPN: 22, 80 y 443 abiertos; 8787 cerrado/filtrado
nmap -Pn -p 22,80,443,8787 10.20.30.1

# Desde Internet: todo cerrado/filtrado
nmap -Pn -p 22,80,443,8787 <IP_PUBLICA>
```

---

## Configuración

Variables de entorno para `install.sh` (todas opcionales):

| Variable | Valor por defecto | Uso |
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

Reaplicar o inspeccionar sin reinstalar:

```bash
sudo ARTEX_VPN_MODE=docker ./install.sh --vpn-only-apply
sudo ./install.sh --vpn-only-status
sudo ./install.sh --vpn-only-remove     # solo cortafuegos; el drop-in SSH permanece
```

---

## Rollback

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

Hazlo solo desde la consola del VPS o con la VPN activa. Al quitar la política, los puertos vuelven
a depender de la configuración de la aplicación y de `sshd`. Si `ufw` está activo, elimina también
las reglas `ufw allow from 10.20.30.0/24 ...` que añadió el instalador.

---

## Claves y secretos

Este repositorio **no** contiene claves. El archivo `.api_key_opencode` fue eliminado. `.env`,
`config.json`, `data/`, `jwt.key`, `*.key` y `*.pem` están en `.gitignore`. Si añades credenciales,
usa `.env` (nunca lo commitees) o la interfaz de la aplicación.

---

## Licencia y atribución

- ScopeWeaver es una obra derivada de [Autumn-27/ARTEX](https://github.com/Autumn-27/ARTEX) y del
  proyecto [cskwork/scopeweaver](https://github.com/cskwork/scopeweaver), bajo **AGPL-3.0**.
  La licencia completa está en [`LICENSE`](LICENSE) (copia de
  [`scopeweaver/LICENSE`](scopeweaver/LICENSE)); consulta también
  [`scopeweaver/docs/PROVENANCE.md`](scopeweaver/docs/PROVENANCE.md).
- Las modificaciones de este repositorio (política VPN-only, scripts de instalación y
  documentación) se distribuyen bajo los mismos términos.
- Shadow-Tunel es un proyecto independiente de [eliaselp](https://github.com/eliaselp/Shadow-Tunel),
  bajo licencia MIT.

---

## Aviso

Herramienta de pruebas de seguridad. Úsala solo contra sistemas propios o con autorización
explícita. El acceso por VPN es una capa adicional; no sustituye la autenticación de la aplicación
ni el mantenimiento de seguridad del sistema.
