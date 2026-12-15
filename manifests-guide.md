# Боевые манифесты Istio: управление трафиком

Этот разбор дополняет лабораторные работы 3.1–3.3 и объясняет, как поля манифестов
управления трафиком меняют поведение запроса. Примеры — в контексте условного
банковского сервиса: интернет-банк и API для мобильного приложения.

Сквозной пример:

- `online.bank.example.ru` — веб-кабинет банка; `api.bank.example.ru` — API для
  мобильного приложения.
- namespace `bank-prod`, сервисы `web`, `api`, `payments`, `accounts`; у `payments`
  две версии — `v1` и `v2`.
- два ЦОД банка — зоны `dc-a` и `dc-b`.

Соглашения:

- Объекты Istio — `networking.istio.io/v1`; Kubernetes — `apps/v1` и `v1`.
  Версия Istio — 1.25.2.
- Команды `k1 ...` — сокращение из `scripts/env.sh` (см. logs-guide).
- Имена, домены, образы, сертификаты условные; на стенде подставьте свои.
- Каждый листинг читается одинаково: YAML, затем таблица «поле — значение — что делает»,
  затем поведение и проверка.
- Значения подобраны как пример; их подбирают под требования сервиса.

Содержание:

1. Карта пути клиента.
2. Каркас: namespace, Deployment, Service.
3. Gateway: вход в кластер.
4. VirtualService: маршрутизация.
5. DestinationRule: подмножества и политики.
6. Канарейка, A/B и зеркалирование.
7. Устойчивость: timeout, повторы, fault.
8. Locality: трафик по зонам.
9. Sidecar: видимость и объём конфигурации.
10. Всё вместе: разбор запроса и сбоев.
11. Справочник, ошибки, чек-лист.

---

# 1. Карта пути клиента

## 1.1. Что за сервис

| Сервис | Роль | Порт | Версии | Кто вызывает |
|---|---|---|---|---|
| `web` | веб-кабинет (страницы и статика) | 8080 | v1 | пользователь через Gateway |
| `api` | API для веб-кабинета и мобильного приложения | 8080 | v1 | Gateway |
| `payments` | платежи | 8080 | v1, v2 | `api` |
| `accounts` | счета и остатки | 8080 | v1 | `api` |

Всё работает в namespace `bank-prod`. `payments` — сервис, на котором показываем
канарейку, откат и выброс больных подов.

## 1.2. Путь запроса от клиента до пода

```text
  клиент (браузер / мобильное приложение)
      |
      |  DNS: online.bank.example.ru, api.bank.example.ru
      v
  внешний L4-балансировщик (ЦОД банка)
      |  TCP 443
      v
  istio-ingressgateway (Envoy)
      |  Gateway: 443 (SNI, сертификат); 80 -> 301 https
      |  VirtualService: Host и путь -> destination
      v
  Service api / web (8080)
      |  DestinationRule: subset, балансировка, пул, outlierDetection
      v
  под: [istio-proxy] -> [приложение]
      |  вызов payments.bank-prod.svc.cluster.local:8080
      v
  VirtualService payments (веса 95/5), DestinationRule payments
      |
      v
  под payments-v1 / payments-v2 (v1 или v2 по весу)
```

По шагам:

1. Клиент открывает `https://online.bank.example.ru` (браузер) или приложение ходит
   на `https://api.bank.example.ru`. DNS отдаёт адрес внешнего балансировщика, тот
   передаёт TCP на `istio-ingressgateway`. DNS и балансировщик вне кластера — Istio
   их не описывает.
2. Envoy шлюза принимает соединение и по SNI (имя из TLS) выбирает сервер Gateway:
   порт 443, `hosts`, `tls`. Сертификат берётся из Secret с именем `credentialName`,
   TLS-рукопожатие заканчивается на шлюзе (`mode: SIMPLE`).
3. Уже расшифрованный HTTP-запрос попадает в маршрут VirtualService для своего Host:
   `online.bank.example.ru` — пути `/api/` идут в `api`, остальное — в `web`;
   `api.bank.example.ru` — всё в `api`.
4. VirtualService указывает `destination`: имя сервиса, subset и порт. Subset описан
   в DestinationRule; там же — балансировка, пул соединений и выброс больных подов.
5. Запрос приходит в под. Sidecar (`istio-proxy`) на входящем порту передаёт его
   приложению.
6. Приложение `api` само вызывает `payments`. Sidecar пода `api` применяет к этому
   вызову VirtualService `payments` (канарейка 95/5) и DestinationRule `payments`.
7. Ответ возвращается по цепочке. Каждый прокси пишет свою строку access-лога —
   как читать эти строки, разобрано в logs-guide.

## 1.3. Какой манифест за какой шаг отвечает

| Шаг | Объект и поля | Что решает | Если поле неверно |
|---|---|---|---|
| Вход | Gateway: `servers[].port`, `hosts`, `tls` | какой Host и по какому TLS обслуживается | 404 или ошибка TLS-рукопожатия |
| Маршрут | VirtualService: `hosts`, `gateways`, `http[].match`, `route` | какой путь куда идёт | нет правила — 404 от Envoy |
| Выбор подов | DestinationRule: `host`, `subsets`, `trafficPolicy` | какие поды получат запрос и как | пустой subset — 503 |
| Устойчивость | VirtualService: `timeout`, `retries`; DestinationRule: `connectionPool`, `outlierDetection` | когда Envoy перестаёт ждать и когда выбрасывает под | 503/504 вместо ответа приложения |
| Зоны | DestinationRule: `localityLbSetting`, метки узлов | в какой ЦОД идёт трафик | запросы в чужой ЦОД |
| Внутренние вызовы | те же VirtualService и DestinationRule в `bank-prod` | маршрут `api` -> `payments` | вызов идёт мимо канарейки |

## 1.4. Общие команды проверки

```text
k1 get gateway,virtualservice,destinationrule -n bank-prod
istioctl analyze -n bank-prod
k1 get pods -n bank-prod -o wide
k1 get endpoints -n bank-prod
k1 logs -n bank-prod -l app=payments -c istio-proxy --tail=20
```

`istioctl analyze` находит ошибки ссылок (нет subset, host не совпадает с Gateway) до
того, как их увидит пользователь. `istioctl proxy-config` покажет итоговую конфигурацию
конкретного прокси: `route`, `listener`, `cluster`, `endpoint`.

---

# 2. Каркас: namespace, Deployment, Service

## 2.1. Namespace с меткой ревизии

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: bank-prod
  labels:
    istio.io/rev: 1-25
```

| Поле | Значение | Что делает |
|---|---|---|
| `metadata.name` | `bank-prod` | namespace сервисов банка |
| `labels.istio.io/rev` | `1-25` | новые поды в namespace получают sidecar ревизии `1-25` |

Метка ревизии действует только на новые поды: после правки метки сделайте
`k1 rollout restart deployment -n bank-prod`. Метка `istio-injection: enabled` включает
инъекцию от ревизии по умолчанию — в одной рабочей конфигурации выбирайте один способ.
В курсе после работы 1.2 используется `istio.io/rev: 1-25`.

## 2.2. Deployment: метки и порт

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: payments-v1
  namespace: bank-prod
spec:
  replicas: 3
  selector:
    matchLabels:
      app: payments
      version: v1
  template:
    metadata:
      labels:
        app: payments
        version: v1
    spec:
      containers:
      - name: payments
        image: registry.bank.example.ru/bank/payments:1.4.2
        ports:
        - name: http
          containerPort: 8080
        readinessProbe:
          httpGet:
            path: /healthz
            port: http
          periodSeconds: 5
```

| Поле | Значение | Что делает |
|---|---|---|
| `spec.replicas` | `3` | три пода версии v1 |
| `selector.matchLabels` | `app: payments, version: v1` | Deployment управляет только этими подами |
| `template.metadata.labels.app` | `payments` | на метку смотрят Service и Sidecar |
| `template.metadata.labels.version` | `v1` | **по этой метке subset в DestinationRule выбирает поды** |
| `containers[].name` | `payments` | имя контейнера приложения для `k1 logs -c payments` |
| `ports[].name` | `http` | имя порта; по нему Istio определяет протокол HTTP |
| `containerPort` | `8080` | порт приложения; на него укажут targetPort и destination.port |
| `readinessProbe` | `GET /healthz` | неготовый под не попадает в endpoints и не получает трафик |

Правила, которые часто нарушают в бою:

- Под `version: v1` обязан быть именно в `template.metadata.labels`, а не только в
  `selector`: DestinationRule берёт метки подов, а не Deployment.
- Порт контейнера лучше назвать (`http`): без имени и без `appProtocol` Istio может
  посчитать порт 8080 непрозрачным TCP, и HTTP-маршруты работать не будут.
- Проверка готовности должна отражать здоровье приложения: под, не прошедший
  readiness, исключается из endpoints самим Kubernetes.

## 2.3. Service: порт и selector

```yaml
apiVersion: v1
kind: Service
metadata:
  name: payments
  namespace: bank-prod
spec:
  selector:
    app: payments
  ports:
  - name: http
    port: 8080
    targetPort: 8080
```

| Поле | Значение | Что делает |
|---|---|---|
| `selector.app` | `payments` | в endpoints попадают поды **обеих** версий, v1 и v2 |
| `ports[].name` | `http` | протокол порта; должен совпадать с именем порта контейнера |
| `ports[].port` | `8080` | порт сервиса; его указываем в `destination.port.number` в VirtualService |
| `ports[].targetPort` | `8080` | порт приложения в поде |

Проверить список подов за сервисом:

```text
k1 get endpoints -n bank-prod payments -o wide
```

В колонке ENDPOINTS будут IP всех подов `payments` — и v1, и v2: Kubernetes не знает
о версиях. Разделяет их не Service, а DestinationRule (subset) и веса VirtualService.
Если после включения маршрута на subset пользователь получает 503, первым делом
сравните метки `version` у подов и в subset.

## 2.4. Связи между полями

| Откуда | Куда | Что должно совпадать |
|---|---|---|
| Deployment `labels.app` | Service `selector.app`, Sidecar `workloadSelector.labels` | `payments` |
| Deployment `labels.version` | DestinationRule `subsets[].labels.version` | `v1` или `v2` |
| Deployment `ports[].name` | Service `ports[].name` | `http` |
| Service `ports[].port` | VirtualService `destination.port.number` | `8080` |
| Namespace `istio.io/rev` | ревизия istiod и метка подов `istio.io/rev` | `1-25` |

---

# 3. Gateway: вход в кластер

Gateway описывает, что слушает шлюз и какие сертификаты использует. Сам шлюз —
обычный Deployment в `istio-system`; Gateway в `bank-prod` выбирает его по метке
`selector`.

```yaml
apiVersion: networking.istio.io/v1
kind: Gateway
metadata:
  name: bank-gateway
  namespace: bank-prod
spec:
  selector:
    istio: ingressgateway
  servers:
  - port:
      number: 80
      name: http
      protocol: HTTP
    hosts:
    - online.bank.example.ru
    - api.bank.example.ru
    tls:
      httpsRedirect: true
  - port:
      number: 443
      name: https
      protocol: HTTPS
    hosts:
    - online.bank.example.ru
    - api.bank.example.ru
    tls:
      mode: SIMPLE
      credentialName: bank-example-ru-tls
      minProtocolVersion: TLSV1_2
```

| Поле | Значение | Что делает |
|---|---|---|
| `metadata.namespace` | `bank-prod` | VirtualService из того же namespace ссылается на Gateway коротким именем |
| `selector` | `istio: ingressgateway` | выбирает поды шлюза по метке; проверяется `k1 get pods -n istio-system -l istio=ingressgateway --show-labels` |
| `servers[0].port` | `80`, `http`, `HTTP` | слушатель 80 для редиректа |
| `servers[0].hosts` | два домена | для каких Host действует сервер |
| `tls.httpsRedirect` | `true` | на 80 отвечает 301 на `https://` с тем же путём |
| `servers[1].port` | `443`, `https`, `HTTPS` | слушатель 443; TLS-рукопожатие заканчивается на шлюзе |
| `servers[1].hosts` | два домена | SNI и Host должны попасть в список |
| `tls.mode` | `SIMPLE` | шлюз терминирует TLS; ещё бывают `PASSTHROUGH` (SNI без расшифровки), `MUTUAL` (проверка клиентского сертификата), `ISTIO_MUTUAL` |
| `tls.credentialName` | `bank-example-ru-tls` | имя Secret типа `kubernetes.io/tls` с `tls.crt` и `tls.key` |
| `tls.minProtocolVersion` | `TLSV1_2` | TLS 1.0 и 1.1 отключены |

Где лежит сертификат и как его создать:

```text
k1 -n istio-system create secret tls bank-example-ru-tls \
  --cert=bank-example-ru.crt --key=bank-example-ru.key
```

Secret должен лежать в namespace, где работает под шлюза (в курсе — `istio-system`),
а не в `bank-prod`. Обновлённый Secret шлюз подхватывает сам, перезапуск пода шлюза
не нужен.

Что получается после применения:

- В шлюзе появляются listener'ы 80 и 443. Проверить:
  `istioctl proxy-config listener deploy/istio-ingressgateway -n istio-system`.
- На 80 запрос с `Host: online.bank.example.ru` получает 301 на
  `https://online.bank.example.ru`:
  `curl -sI http://$INGRESS_HOST -H 'Host: online.bank.example.ru' | head -3`.
- На 443 клиент по SNI получает сертификат для своего имени и после handshake
  попадает в маршрут по Host. Если Host не описан ни в одном VirtualService,
  Envoy вернёт 404 — одного Gateway для доставки трафика мало.
- Если сертификат выписан на другие имена (SAN), браузер и `curl` дадут ошибку TLS
  ещё до HTTP. Wildcard `*.bank.example.ru` покрывает `online` и `api`, но не
  `a.b.bank.example.ru` — wildcard действует на один уровень поддомена.

Немного российской специфики — только то, что важно эксплуатации:

- Сертификат для публичного домена банка обычно выпускает НУЦ Минцифры или
  внутренний УЦ банка. Для Istio это один и тот же Secret; важно, чтобы SAN
  покрывал все имена в `hosts`.
- Домены `.рф` в `hosts` записываются в punycode (`xn--...`): HTTP Host и SNI
  передаются в ASCII. Браузер и `curl` с кириллическим доменом переводят его сами.
- Если политика требует ГОСТ TLS на внешнем периметре, его терминируют до Istio —
  на криптошлюзе или отечественном балансировщике. Envoy Gateway работает с TLS 1.2/1.3
  на стандартных наборах шифров, ГОСТ-наборов в нём нет.

Типичные ошибки:

- Secret создан в `bank-prod` — шлюз его не видит, TLS не поднимается.
- Домен в `hosts` Gateway и в `hosts` VirtualService различается (`www`, `.ru`,
  опечатка) — 404.
- Порт 443 не проброшен внешним балансировщиком или не объявлен у шлюза —
  соединение до Envoy просто не доходит.
- На 443 вместо `HTTPS` указан `HTTP` — TLS не терминируется, клиент получает ошибку.

---

# 4. VirtualService: маршрутизация

VirtualService отвечает за «какие запросы и куда»: сопоставляет Host, путь и заголовки
и направляет в `destination`. Для внешнего трафика он привязан к Gateway, для
внутренних вызовов — работает в sidecar'ах mesh.

## 4.1. Маршрут для веб-кабинета

```yaml
apiVersion: networking.istio.io/v1
kind: VirtualService
metadata:
  name: online
  namespace: bank-prod
spec:
  hosts:
  - online.bank.example.ru
  gateways:
  - bank-gateway
  http:
  - match:
    - uri:
        prefix: /api/
    route:
    - destination:
        host: api.bank-prod.svc.cluster.local
        port:
          number: 8080
      weight: 100
    headers:
      request:
        add:
          x-bank-channel: online
    timeout: 3s
  - route:
    - destination:
        host: web.bank-prod.svc.cluster.local
        port:
          number: 8080
      weight: 100
```

Второй VirtualService — для мобильного API; он такой же по смыслу, но со своим Host:

```yaml
apiVersion: networking.istio.io/v1
kind: VirtualService
metadata:
  name: api
  namespace: bank-prod
spec:
  hosts:
  - api.bank.example.ru
  gateways:
  - bank-gateway
  http:
  - route:
    - destination:
        host: api.bank-prod.svc.cluster.local
        port:
          number: 8080
```

| Поле | Значение | Что делает |
|---|---|---|
| `hosts` | имена хостов | для каких Host действует VirtualService; для Gateway это Host запроса, для mesh — имя сервиса |
| `gateways` | `bank-gateway` | к каким шлюзам привязан маршрут; Gateway из другого namespace указывают как `namespace/name` |
| `http` | список правил | проверяются сверху вниз; срабатывает первое подошедшее |
| `match[].uri.prefix` | `/api/` | пути, начинающиеся с `/api/` |
| `route[].destination.host` | `api.bank-prod.svc.cluster.local` | сервис, куда идёт запрос; в своём namespace допустимо короткое `api` |
| `route[].destination.port.number` | `8080` | порт **сервиса** (не targetPort и не containerPort) |
| `route[].weight` | `100` | вес назначения; сумма весов в правиле — 100 |
| `headers.request.add` | `x-bank-channel: online` | добавляет заголовок к запросу в сервис; `set` перезаписывает, `remove` удаляет |
| `timeout` | `3s` | сколько ждать ответа от сервиса; подробнее — раздел 7 |

Если поле `gateways` не указано, VirtualService действует только на sidecar'ы mesh —
на трафик с ingress он не повлияет. Если `match` не указан, правило подходит всем
запросам: такое правило должно стоять последним.

Что получается:

- `GET https://online.bank.example.ru/api/v1/payments` уходит в `api:8080` с
  заголовком `x-bank-channel: online`.
- `GET https://online.bank.example.ru/` уходит в `web:8080` — срабатывает правило
  без `match`.
- `GET https://api.bank.example.ru/accounts` уходит в `api:8080` через VirtualService
  `api`.
- Запрос с чужим Host или путём, под который нет правила, получит 404 от Envoy.

## 4.2. Ещё поля, которые обычно нужны

**Порядок правил.** Если правило без `match` (второе в примере выше) поставить
первым, оно перехватит всё, и `/api/` уйдёт в `web`. Сначала — точные правила,
в конце — правило по умолчанию.

**Rewrite.** Если сервис не знает префикса `/bank/`, его срезают до маршрутизации:

```yaml
  - match:
    - uri:
        prefix: /bank/
    rewrite:
      uri: /
    route:
    - destination:
        host: api.bank-prod.svc.cluster.local
        port:
          number: 8080
```

Запрос `/bank/accounts` уходит в сервис как `/accounts`: при `rewrite.uri` совпавшая
часть префикса заменяется указанным значением. `rewrite.authority` меняет заголовок
Host — им удобно привести имя к тому, которое ждёт сервис.

**Redirect.** Вместо маршрута можно отдать редирект:

```yaml
  - match:
    - uri:
        exact: /old
    redirect:
      uri: /new
      redirectCode: 301
```

Поля: `uri`, `authority`, `scheme`, `redirectCode`. Редирект не вызывает сервис —
ответ формирует Envoy.

**Сопоставление по заголовкам и меткам источника.** `match[].headers` проверяет
заголовок (`exact`, `prefix` или `regex`), `match[].sourceLabels` — метки пода-клиента
(например, `app: api`). Это основа A/B-маршрутов в разделе 6.

**Видимость и делегирование.** `exportTo` ограничивает namespace'ы, в которых виден
объект; `delegate` передаёт маршрутизацию другому VirtualService. В небольших
банковских конфигурациях обычно не нужны, но встречаются в больших mesh.

Типичные ошибки:

- `gateways` не указан — маршрут есть, но только для sidecar'ов; ingress его не видит.
- `hosts` не совпадает с `hosts` Gateway или опечатка в домене — 404.
- Правило по умолчанию стоит первым — частные маршруты не работают.
- `prefix: /api` без завершающего `/` совпадает и с `/api2` — трафик уходит не туда.
- В `destination.port.number` указан `targetPort`/`containerPort` вместо порта
  Service — маршрут не находит кластер.
- `subset` не описан в DestinationRule — 503; `istioctl analyze` предупредит о
  неизвестном subset.

Проверка:

```text
istioctl analyze -n bank-prod
istioctl proxy-config route deploy/istio-ingressgateway -n istio-system
k1 get virtualservice -n bank-prod -o yaml
```

---
# 5. DestinationRule: подмножества и политики

DestinationRule описывает, как sidecar работает с конкретным сервисом-назначением:
какие у него версии (subsets), как выбирать под, сколько держать соединений и когда
перестать слать трафик на больной под.

```yaml
apiVersion: networking.istio.io/v1
kind: DestinationRule
metadata:
  name: payments
  namespace: bank-prod
spec:
  host: payments
  trafficPolicy:
    loadBalancer:
      simple: LEAST_CONN
    connectionPool:
      tcp:
        maxConnections: 100
        connectTimeout: 1s
      http:
        http1MaxPendingRequests: 50
        http2MaxRequests: 200
        maxRequestsPerConnection: 100
        idleTimeout: 60s
    outlierDetection:
      consecutive5xxErrors: 5
      interval: 10s
      baseEjectionTime: 30s
      maxEjectionPercent: 50
  subsets:
  - name: v1
    labels:
      version: v1
  - name: v2
    labels:
      version: v2
```

| Поле | Значение | Что делает |
|---|---|---|
| `host` | `payments` | сервис-назначение; правило применяется в sidecar'ах, которые вызывают `payments` |
| `trafficPolicy` | — | общая политика для всех подсетов и эндпоинтов |
| `loadBalancer.simple` | `LEAST_CONN` | на под с наименьшим числом активных запросов; варианты `ROUND_ROBIN`, `RANDOM`, `PASSTHROUGH` |
| `connectionPool.tcp.maxConnections` | `100` | максимум одновременных HTTP/1.1 и TCP-соединений к назначению |
| `connectionPool.tcp.connectTimeout` | `1s` | сколько ждать установления TCP-соединения |
| `connectionPool.http.http1MaxPendingRequests` | `50` | сколько запросов HTTP/1.1 может ждать свободного соединения |
| `connectionPool.http.http2MaxRequests` | `200` | максимум одновременных активных запросов (HTTP/2) |
| `connectionPool.http.maxRequestsPerConnection` | `100` | после 100 запросов соединение закрывается и открывается заново; `0` — без ограничения |
| `connectionPool.http.idleTimeout` | `60s` | простаивающее соединение закрывается через 60 с |
| `outlierDetection.consecutive5xxErrors` | `5` | пять 5xx подряд — и под выбрасывается из балансировки |
| `outlierDetection.interval` | `10s` | период, за который считается серия ошибок |
| `outlierDetection.baseEjectionTime` | `30s` | минимальная пауза до возврата пода |
| `outlierDetection.maxEjectionPercent` | `50` | одновременно можно исключить не более половины подов |
| `subsets[].name` | `v1`, `v2` | имена, на которые ссылается VirtualService |
| `subsets[].labels.version` | `v1`, `v2` | метки подов, попадающих в subset |

## 5.1. Что это поведение значит

**Лимиты circuit breaking действуют в каждом sidecar отдельно.** `connectionPool`
проверяется в Envoy клиента (в поде `api`), а не в `payments`. Поэтому при двадцати
параллельных запросах с одного клиента лимит `maxConnections: 1` даёт 503 с флагом
`UO` (upstream overflow), даже если у `payments` ресурсов достаточно. В бою лимиты
ставят по реальной конкурентности одного клиента и проверяют на нагрузке.

**Выброс больного пода (outlierDetection).** Пять 5xx подряд в пределах `interval`
исключают под из балансировки на `baseEjectionTime`; при повторных выбросах пауза
растёт. Пока под исключён, трафик идёт на остальные; `maxEjectionPercent: 50`
оставляет половину подов, чтобы сервис не остался без получателей. После паузы под
возвращается в ротацию и снова проверяется ответами.

**Балансировка.** `simple: LEAST_CONN` учитывает активные запросы к поду.
Для липких сессий (например, корзина или сессия клиента) есть `consistentHash`:

```yaml
    loadBalancer:
      consistentHash:
        httpCookie:
          name: bank-session
          ttl: 0s
```

Один и тот же `bank-session` ведёт на один под. Вместо cookie можно хешировать по
`httpHeaderName`, `useSourceIp` или параметру запроса. Хеширование выполняется в
каждом sidecar отдельно, поэтому cookie должно вести на под одинаково у всех
клиентов сервиса.

**Порты и TLS.** `portLevelSettings` задаёт отдельную политику для порта — например,
другие лимиты для gRPC-порта. `tls` нужен для внешних назначений (`SIMPLE`,
`MUTUAL`); внутренний mTLS включается политикой PeerAuthentication в модуле 4.

**Подмножества.** `subsets` не сужают Service и не удаляют поды из endpoints:
Service по-прежнему видит v1 и v2. Subset — это фильтр, по которому Envoy выбирает
поды при маршрутизации. Если метки subset не совпали ни с одним подом, subset пуст,
и VirtualService со ссылкой на него даёт 503.

Типичные ошибки:

- Метки `version` в subset не совпадают с метками подов — 503 (no healthy upstream).
- `host` другой (другое имя или namespace) — DestinationRule не применяется вовсе.
- Лимиты `connectionPool` взяты из лабораторной (`1`) и не проверены на бою —
  постоянные 503 `UO` под обычной нагрузкой.
- `maxEjectionPercent: 100` при неустойчивой зависимости — есть риск выбросить
  все поды сразу.
- `outlierDetection` срабатывает на реальные 5xx от приложения; 503 от переполнения
  очереди локальны и хост не выбрасывают (как в работе 3.3).

Проверка:

```text
istioctl proxy-config cluster <pod> -n bank-prod
istioctl proxy-config endpoint <pod> -n bank-prod
k1 logs -n bank-prod -l app=payments -c istio-proxy --tail=20
```

В access-логе клиента ищите `response_code` и `response_flags`: `UO` — переполнение
пула, `UH` — нет здоровых получателей, `UT` — таймаут.

---

# 6. Канарейка, A/B и зеркалирование

Все три сценария живут в VirtualService и опираются на subsets из DestinationRule.
На один host держите один VirtualService: два объекта с одним host Istio объединяет,
и разбирать порядок правил становится сложнее.

## 6.1. Канарейка по весам

```yaml
apiVersion: networking.istio.io/v1
kind: VirtualService
metadata:
  name: payments
  namespace: bank-prod
spec:
  hosts:
  - payments
  http:
  - route:
    - destination:
        host: payments
        subset: v1
      weight: 95
    - destination:
        host: payments
        subset: v2
      weight: 5
```

| Поле | Значение | Что делает |
|---|---|---|
| `hosts` | `payments` | короткое имя сервиса в своём namespace; это маршрут для sidecar'ов |
| `gateways` | не задано | маршрут только для внутренних вызовов, не для ingress |
| `route[].destination.subset` | `v1`, `v2` | версии из DestinationRule `payments` |
| `route[].weight` | `95`, `5` | доли запросов; сумма — 100 |

Веса выбираются для каждого запроса (для HTTP), а не для соединения: при 95/5 из
ста запросов v2 получит в среднем пять, но конкретное число «плавает». Поэтому
канарейку оценивают по метрикам и логам, а не по десяти запросам.

Как выкатывают:

1. 95/5 — v2 получает малую долю, смотрят ошибки и задержки v2 в метриках, логах,
   трейсах.
2. 50/50 — расширяют долю, если ошибок нет.
3. 100 на v2 — когда v2 подтверждена; после этого v1 можно уменьшить replicas.

Откат — вернуть прежние веса (или применить предыдущую версию манифеста из Git).
Именно поэтому VirtualService и DestinationRule хранят в Git рядом с кодом.

Проверка распределения:

```text
k1 logs -n bank-prod -l app=payments -c istio-proxy --tail=20 --prefix
k1 get virtualservice payments -n bank-prod -o yaml
```

В Kiali на графе видно распределение запросов по версиям; в Prometheus — разрез
метрики `istio_requests_total` по метке версии.

## 6.2. A/B по заголовку

A/B — это не доля, а признак пользователя: в v2 идут только запросы с определённым
заголовком (так гоняют новую версию внутренние тестировщики или сотрудники).

```yaml
apiVersion: networking.istio.io/v1
kind: VirtualService
metadata:
  name: payments-ab
  namespace: bank-prod
spec:
  hosts:
  - payments
  http:
  - match:
    - headers:
        x-bank-test:
          exact: canary
    route:
    - destination:
        host: payments
        subset: v2
  - route:
    - destination:
        host: payments
        subset: v1
```

| Поле | Значение | Что делает |
|---|---|---|
| `match[].headers.x-bank-test.exact` | `canary` | правило срабатывает только с этим заголовком |
| первый `route` | `subset: v2` | обладатели заголовка идут в v2 |
| второй `route` | `subset: v1` | все остальные идут в стабильную v1 |

Заголовок легко подделать: это маршрутизация, а не контроль доступа. Для внутренних
тестировщиков лучше отдельный под с меткой и `match[].sourceLabels` (например,
`app: qa-клиент`) — это работает, только если запрос идёт из пода mesh.

Проверка — с заголовком и без:

```text
curl -s -o /dev/null -w "%{http_code}\n" \
  -H 'x-bank-test: canary' http://payments.bank-prod:8080/healthz
```

## 6.3. Зеркалирование

Зеркалирование отправляет копию запроса в новую версию, а пользователю возвращается
ответ стабильной. Так проверяют v2 на реальном трафике, не рискуя клиентами.

```yaml
apiVersion: networking.istio.io/v1
kind: VirtualService
metadata:
  name: payments
  namespace: bank-prod
spec:
  hosts:
  - payments
  http:
  - route:
    - destination:
        host: payments
        subset: v1
      weight: 100
    mirror:
      host: payments
      subset: v2
    mirrorPercentage:
      value: 10.0
```

| Поле | Значение | Что делает |
|---|---|---|
| `mirror.host`, `mirror.subset` | `payments`, `v2` | куда уходит копия запроса |
| `mirrorPercentage.value` | `10.0` | копируется 10% запросов; `100` — все |
| `route` | `v1`, `weight: 100` | ответ пользователю формирует только v1 |

Ответы v2 отбрасываются: ошибка в v2 не влияет на клиента, но копии создают
нагрузку на v2 и на сеть. Для платежей зеркалируют только безопасные операции
чтения: копия POST на создание платежа — это второй платёж. Если сервис меняет
состояние, зеркалирование не используют.

Проверка: в логах подов v2 появляются входящие запросы, на которые клиент не
получил ответа v2:

```text
k1 logs -n bank-prod -l app=payments,version=v2 -c istio-proxy --tail=20
```

---
# 7. Устойчивость: timeout, повторы, fault

## 7.1. Timeout и повторы

```yaml
apiVersion: networking.istio.io/v1
kind: VirtualService
metadata:
  name: payments
  namespace: bank-prod
spec:
  hosts:
  - payments
  http:
  - route:
    - destination:
        host: payments
        subset: v1
    timeout: 2s
    retries:
      attempts: 2
      perTryTimeout: 500ms
      retryOn: connect-failure,reset,5xx
      retryRemoteLocalities: false
```

| Поле | Значение | Что делает |
|---|---|---|
| `timeout` | `2s` | бюджет на весь запрос, включая повторы; по истечении Envoy отдаёт 504 с флагом `UT`; по умолчанию таймаут выключен |
| `retries.attempts` | `2` | число повторов сверх первой попытки: всего до трёх попыток; `0` — без повторов |
| `retries.perTryTimeout` | `500ms` | таймаут каждой попытки |
| `retries.retryOn` | `connect-failure,reset,5xx` | при каких отказах повторять: нет соединения, сброс, ответ 5xx |
| `retries.retryRemoteLocalities` | `false` | запрещает повтор в другую зону; `true` — разрешает |

Повторяются только отказы из `retryOn`; ответ 4xx повторять не нужно — это ошибка
клиента. Если хотите дать все три попытки, ставьте общий `timeout` не меньше
`perTryTimeout` × 3; в примере это `500ms × 3 = 1.5s`, а `timeout: 2s` его покрывает.

Повторы увеличивают нагрузку на сервис-зависимость: каждая попытка — отдельный
запрос. Для платёжных операций (перевод, создание платежа) повторы опасны: тот же
запрос придёт дважды. Такие маршруты либо не получают `retries`, либо получают
`attempts: 0`, а идемпотентность обеспечивает приложение (Idempotency-Key).

Помните про собственные таймауты приложения: если приложение бросает запрос через
3s, а `timeout: 10s`, Envoy не успеет ограничить ничего — 504 от Envoy не будет,
клиент увидит ошибку приложения. Envoy-таймаут должен быть меньше ожидания
приложения. Как это выглядит на стенде — в работе 3.2.

Проверка:

```text
istioctl proxy-config route <pod> -n bank-prod -o json | grep -c retryPolicy
k1 logs -n bank-prod -l app=payments -c istio-proxy --tail=40 | grep 504
```

## 7.2. Fault injection — только для проверки

Fault injection позволяет проверить, как сервис и клиенты переживают задержку или
ошибку зависимости, не трогая код. В бой такое правило не идёт — только под
отдельным заголовком или в тестовом namespace.

Задержка:

```yaml
    fault:
      delay:
        percentage:
          value: 100
        fixedDelay: 5s
```

Немедленная ошибка без вызова сервиса:

```yaml
    fault:
      abort:
        percentage:
          value: 10
        httpStatus: 503
```

| Поле | Значение | Что делает |
|---|---|---|
| `fault.delay.fixedDelay` | `5s` | Envoy задерживает запрос на 5 с перед отправкой в сервис |
| `fault.abort.httpStatus` | `503` | Envoy отвечает 503 сам, не обращаясь к сервису |
| `percentage.value` | `100` / `10` | доля запросов, к которым применяется эффект |

`percentage.value: 100` в примере задержки — как в работе 3.2: задержка действует
на всех. В боевой проверке ограничивают долю (10 процентов) и/или сочетают с `match`
по заголовку, чтобы страдали только тестовые клиенты. После проверки правило
удаляют.

---

# 8. Locality: трафик по зонам

Envoy знает зону каждого эндпоинта из EDS: она берётся из меток узла
`topology.kubernetes.io/zone` и `topology.kubernetes.io/region`. Для банка это два
ЦОД: `dc-a` и `dc-b` в одном регионе `ru`.

```text
k1 label node node1 topology.kubernetes.io/zone=dc-a topology.kubernetes.io/region=ru
k1 label node node2 topology.kubernetes.io/zone=dc-b topology.kubernetes.io/region=ru
```

В DestinationRule сервиса задают политику локальности и выброс подов:

```yaml
    loadBalancer:
      localityLbSetting:
        enabled: true
        failover:
        - from: dc-a
          to: dc-b
        - from: dc-b
          to: dc-a
    outlierDetection:
      consecutive5xxErrors: 5
      interval: 10s
      baseEjectionTime: 30s
      maxEjectionPercent: 50
```

| Поле | Значение | Что делает |
|---|---|---|
| `localityLbSetting.enabled` | `true` | включает балансировку по зонам |
| `failover[].from` | `dc-a` | исходная зона |
| `failover[].to` | `dc-b` | куда переключиться, если в исходной не осталось здоровых подов |
| `outlierDetection` | — | выброс больных подов |

Поведение: пока в зоне, где находится под-клиент, есть здоровые эндпоинты сервиса,
трафик идёт в свою зону. Если локальные поды кончились или начали отдавать 5xx,
начинает работать failover — по списку из `failover` (или на следующую зону
региона, если список не задан). Политика локальности действует только при заданном
`outlierDetection` в DestinationRule этого сервиса (работа 3.3).

В курсе это проверяют, переставляя `productpage` то в zone1, то в zone2: ответ
меняется с reviews-v1 на reviews-v2. Для банка смысл тот же: под `api` в `dc-a`
ходит в поды `payments` в `dc-a`, а при отказе зоны — в `dc-b`.

Для банка важно, что оба ЦОД находятся в России: failover-список ограничен
российскими зонами, и трафик с данными клиентов не уходит за пределы страны.

Проверка:

```text
k1 get pods -n bank-prod -o wide
istioctl proxy-config endpoint <pod> -n bank-prod -o json
```

Колонка NODE в `k1 get pods -o wide` показывает узел пода; в JSON endpoint'ов есть
locality. Сразу после переключения возможен короткий период, пока istiod и Envoy
обновляют эндпоинты, — повторите проверку через 10 секунд.

---

# 9. Sidecar: видимость и объём конфигурации

Без ресурса Sidecar прокси получает конфигурацию всех сервисов mesh. Для банка
это тысячи кластеров в памяти каждого sidecar. Sidecar ограничивает, какие сервисы
вообще попадают в конфигурацию конкретного набора подов.

```yaml
apiVersion: networking.istio.io/v1
kind: Sidecar
metadata:
  name: payments
  namespace: bank-prod
spec:
  workloadSelector:
    labels:
      app: payments
  egress:
  - hosts:
    - "bank-prod/accounts.bank-prod.svc.cluster.local"
    - "istio-system/*"
```

| Поле | Значение | Что делает |
|---|---|---|
| `workloadSelector.labels.app` | `payments` | Sidecar применяется только к подам `payments`; без селектора — ко всем подам namespace |
| `egress[].hosts` | `bank-prod/accounts...` | список сервисов, которые sidecar видит исходящими |
| `egress[].hosts` | `istio-system/*` | все сервисы namespace `istio-system` |

Формат записи в `hosts` — `namespace/имя-сервиса`; маска `*` допустима для сервисов
namespace. В списке должны быть все зависимости: `payments` вызывает `accounts`, его
и оставляем. Если зависимость забыть, конфигурация станет меньше, но приложение
частично сломается — как в работе 9.2, где страница отдавала 200, а блоки от
details и ratings исчезали.

После создания Sidecar поды пересоздают — в работе 9.2 так и делают:

```text
k1 rollout restart deployment -n bank-prod payments-v1
k1 exec -n bank-prod <pod> -c istio-proxy -- \
  curl -s localhost:15000/clusters | grep -c "outbound|"
```

Число кластеров должно заметно упасть. `Sidecar` — это оптимизация и одновременно
ограничение: он уменьшает объём xDS и закрывает сервису доступ к лишним
направлениям. Дополнительно исходящий трафик можно ограничить режимом
`REGISTRY_ONLY` в MeshConfig, но это уже настройка всего mesh, а не одного сервиса.

---
# 10. Всё вместе: разбор запроса и сбоев

## 10.1. Что из чего собрано

| Объект | Имя | Роль на пути |
|---|---|---|
| Namespace | `bank-prod` | метка `istio.io/rev: 1-25` включает sidecar |
| Deployment | `web-v1`, `api-v1`, `payments-v1`, `payments-v2`, `accounts-v1` | поды с метками `app` и `version` |
| Service | `web`, `api`, `payments`, `accounts` | стабильные имена, порты, endpoints |
| Gateway | `bank-gateway` | вход 443/80, TLS-терминация |
| VirtualService | `online`, `api` | маршруты внешних хостов |
| VirtualService | `payments` | веса канарейки, timeout и повторы |
| DestinationRule | `payments` | subsets, балансировка, пул, outlier, locality |
| Sidecar | `payments` | ограничение видимости |
| Secret | `bank-example-ru-tls` | сертификат шлюза |

DestinationRule для `api` и `web` в разборе не показан, чтобы не повторяться: он
устраивается так же, как `payments`, — обычно без subsets, но с `connectionPool`,
`outlierDetection` и `localityLbSetting`.

## 10.2. Порядок применения

1. Namespace с меткой ревизии.
2. Deployment и Service; дождаться Ready.
3. DestinationRule с subsets.
4. VirtualService (сначала 100% на v1).
5. Secret и Gateway (до включения трафика).
6. Sidecar — после проверки полного списка зависимостей.

Если применить VirtualService раньше DestinationRule, часть запросов короткое время
будет получать 503 на несуществующий subset. Gateway без Secret не поднимет 443 с
сертификатом. В GitOps (модуль 9) порядок задают sync-wave и health-проверки, но
правило то же: зависимости сначала.

## 10.3. Обычный запрос

1. `GET https://online.bank.example.ru/api/v1/payments` приходит на 443; SNI
   `online.bank.example.ru` выбирает сервер Gateway, сертификат — из Secret.
2. VirtualService `online` находит `uri.prefix: /api/` и отправляет в
   `api.bank-prod.svc.cluster.local:8080`, добавляя `x-bank-channel: online`.
3. Sidecar `api` получает запрос; Envoy выбирает под по политике DestinationRule.
4. `api` вызывает `payments`: VirtualService `payments` выбирает subset по весу
   (95 v1 / 5 v2), DestinationRule — под по `LEAST_CONN`, при отказе — следующие.
5. `payments` отвечает; `api` отвечает клиенту; access-логи трёх прокси содержат
   `request_id` одного запроса.

## 10.4. Сбои

**v2 на канарейке отдаёт 5xx.** 5% запросов получают ошибку; сработавшие повторы
увеличивают поток на v2 втрое. Через 5 подряд 5xx под v2 выпадает из балансировки
(`outlierDetection`), но если плоха вся версия v2, её поды продолжают получать свои
5% и отвечать ошибкой. Действие — быстро вернуть веса 100% на v1 и разбирать логи
v2. Именно поэтому канарейку начинают с 5%, а не с 50.

**Зависимость тормозит.** `api` ждёт `payments` дольше `timeout: 2s` — пользователь
получает 504 (`UT`) от Envoy. Если приложение бросает ожидание раньше, 504 может не
появиться: в логе будет отмена, а не таймаут Envoy.

**Зона `dc-a` недоступна.** Локальных подов `payments` в `dc-a` не осталось или они
выброшены `outlierDetection` — locality переключает трафик на `dc-b`. Если
`outlierDetection` не задан, политика локальности не сработает.

**Ошибка в конфигурации.** Опечатка в `hosts` Gateway — 404; неизвестный subset —
503 `UH`; `targetPort` вместо порта Service — маршрут не находит кластер; незакрытая
зависимость в Sidecar — приложение ломается частично, а HTTP-код может остаться 200.
Здесь помогают `istioctl analyze` и сравнение меток.

## 10.5. Посмотреть конфигурацию прокси

```text
istioctl proxy-config route <pod-api> -n bank-prod
istioctl proxy-config cluster <pod-api> -n bank-prod
istioctl proxy-config endpoint <pod-api> -n bank-prod
istioctl proxy-config listener deploy/istio-ingressgateway -n istio-system
```

Route — куда пойдёт запрос; cluster — какие subsets и параметры пула/outlier;
endpoint — какие поды и в каких зонах; listener — что слушает шлюз. Это четыре
ответа на вопрос «почему трафик пошёл именно так».

---

# 11. Справочник, ошибки, чек-лист

## 11.1. Быстрые правила

- Один VirtualService на host; правила с `match` — выше правила по умолчанию.
- `destination.port.number` — порт Service, не `targetPort`.
- `subset` должен существовать в DestinationRule и совпадать с метками подов.
- Сумма весов в правиле — 100; для HTTP веса работают на каждый запрос.
- A/B по заголовку — маршрутизация, не контроль доступа.
- Зеркалирование — только для безопасных/идемпотентных операций.
- `timeout` по умолчанию выключен; общий бюджет должен покрывать попытки.
- Повторы только там, где запрос идемпотентен; `attempts: 0` их выключает.
- `connectionPool` и `outlierDetection` — в каждом sidecar; лимиты ставят по нагрузке.
- `outlierDetection` не выбрасывает под из-за локальных 503 переполнения.
- Locality требует меток на узлах и `outlierDetection` в DR сервиса.
- `Sidecar` — все зависимости в `egress.hosts`; иначе часть трафика ломается.
- Gateway: TLS-секрет — в namespace шлюза, SAN — на все hosts, TLS ≥ 1.2.
- Каждое изменение — через `istioctl analyze`, тестовый namespace, Git.

## 11.2. Симптом → причина → где смотреть

| Симптом | Вероятная причина | Где смотреть |
|---|---|---|
| 404, `NR` | VirtualService не привязан к Gateway, Host/путь не описан | route на gateway, VirtualService |
| 503, `UH` | subset пуст, метки не совпали, поды не Ready | endpoints, subsets |
| 503, `UO` | переполнение `connectionPool` | DestinationRule, нагрузка |
| 504, `UT` | таймаут Envoy или `perTryTimeout` | VirtualService timeout/retries, задержка |
| ошибка TLS | Secret не в namespace шлюза, SAN, протокол | secret, Gateway, `curl -v` |
| трафик не идёт в v2 | вес 0, не тот subset, VirtualService не активен | VirtualService, DR, route |
| после Sidecar часть блоков пропала | неполный список зависимостей | Sidecar, число кластеров |
| трафик в чужую зону | нет меток зон или `outlierDetection` | node labels, DR, endpoints |

## 11.3. Чек-лист ревью

1. Host в VirtualService совпадает с Gateway и с именем в сертификате.
2. Gateway слушает 443, Secret — в namespace шлюза, TLS не ниже 1.2.
3. Для каждого subset есть DestinationRule с реальными метками подов.
4. `destination.port.number` равен порту Service.
5. Правила VirtualService упорядочены, правило по умолчанию последнее.
6. Веса в сумме дают 100, есть план по метрикам и откату.
7. Timeout меньше таймаута приложения; retries — только для идемпотентных запросов.
8. A/B-заголовок не используется как способ доступа.
9. Mirror — только на чтение, нагрузка учтена.
10. Лимиты пула и `outlierDetection` рассчитаны на боевую нагрузку.
11. Метки зон на узлах; failover не выводит трафик за пределы РФ.
12. Sidecar включает все зависимости.
13. `istioctl analyze` чист или предупреждения осознаны.
14. Изменения в Git, проверены в тестовом namespace.
15. После применения — curl, метрики, логи, `proxy-config`.

## 11.4. Соответствие лабораторным работам

| Раздел | Что разобрано | Работа |
|---|---|---|
| 2 | инъекция, метки, порты | 1.1, 1.2 |
| 3 | Gateway, TLS-терминация | 1.2, 5.1 |
| 4 | маршруты по Host и пути | 3.1, 5.1 |
| 5 | subsets, LB, пул, outlier | 3.1, 3.3 |
| 6 | канарейка, A/B, зеркалирование | 3.1, 3.2, 3.3 |
| 7 | timeout, повторы, fault | 3.2 |
| 8 | locality | 3.3 |
| 9 | Sidecar | 9.2 |

За рамками модуля остались безопасность (mTLS, PeerAuthentication,
AuthorizationPolicy — модуль 4), темы API-gateway (CORS, JWT, rate limiting — модуль 5)
и ServiceEntry для внешних интеграций (работа 5.3). Их манифесты устроены так же:
поля те же, меняется объект.

**Короткая формула:** Host и путь определяют маршрут → Gateway и VirtualService
выбирают destination → DestinationRule выбирает под и политику → sidecar применяет
timeout, повторы, пул, outlier, locality → access-лог и метрики показывают, что
произошло.
