# Практики 1.2, 2.1, 2.2: как читать вывод команд и логов

Этот разбор дополняет лабораторные работы. Он не заменяет шаги, а объясняет, что именно показывают команды, которые студент выполняет в ходе практик.

Некоторые общие замечания:

- Команды `k1 ...` — это `kubectl --kubeconfig ~/.kube/config-cluster1 ...`, сокращение из `scripts/env.sh`.
- `-n <namespace>` — namespace, `-l app=...` — выбор подов по метке, `-c <container>` — выбор контейнера внутри пода.
- В примерах ниже IP-адреса, имена подов, идентификаторы и числовые значения взяты из одного прогона. На вашем стенде они будут другими (в том числе `$INGRESS_HOST` может иметь другой адрес); важно, из каких полей они состоят и как связаны между собой.
- Вывод команд можно читать по одной и той же схеме: **объект → его состояние → метка/порт → запрос → агрегированная метрика → трейс**.
- Многоточие `...` внутри примеров вывода означает пропущенные строки; это не часть вывода команды.

Содержание:

1. Общие элементы вывода: `k1 get pods`, `helm`, `istioctl proxy-status`, `k1 logs`, логи istiod и аддонов.
2. Практика 1.2: Helm-ревизии, переключение namespace, имитация сбоя и откат.
3. Практика 2.1: аддоны, PromQL, access-логи, Grafana и Kiali.
4. Практика 2.2: трейсинг, инцидент с 503 и инцидент с задержкой.
5. Справочник: флаги Envoy, коды ответов, связка логов/метрик/трейсов.

---

# 1. Общие элементы вывода

## 1.1. `k1 get pods`: что означает READY и STATUS

```text
NAME                              READY   STATUS    RESTARTS   AGE
details-v1-7cb74d9479-j4k9x       2/2     Running   0          15m
productpage-v1-5d9c589457-k8wrv   2/2     Running   0          15m
```

- `READY` — сколько контейнеров пода готовы. `2/2` в bookinfo означает два контейнера: приложение (контейнер называется по имени сервиса — `productpage`, `details`, `reviews` или `ratings`) и sidecar `istio-proxy`. `1/1` — один контейнер, например у istiod, gateway или аддонов.
- `STATUS` — фаза пода. `Running` — под запущен. `PodInitializing` или `Init:0/1` — ещё выполняются init-контейнеры (в mesh это `istio-init`, который настраивает iptables); обычно это временное состояние при старте. `Terminating` — под удаляется.
- `RESTARTS` — число перезапусков контейнеров. В норме 0.
- `AGE` — сколько времени прошло с создания пода. У перезапущенных после rollout подов возраст маленький, у остальных больше.

Команда ожидания:

```text
$ k1 wait --for=condition=Ready pods --all -n bookinfo --timeout=180s
pod/details-v1-7cb74d9479-j4k9x condition met
...
```

`condition met` — под(ы) перешли в нужное состояние. Для `k1 wait --for=delete pod ...` то же сообщение означает, что под удалён; для `k1 wait --for=condition=Available deployment/...` — что Deployment доступен.

## 1.2. `helm` и `istioctl proxy-status`

`helm install` и `helm upgrade`:

```text
STATUS: deployed
REVISION: 1
```

- `STATUS: deployed` — релиз Helm установлен/обновлён успешно.
- `REVISION` в выводе Helm — **номер ревизии самого Helm-релиза** (первая установка — 1, первое обновление — 2 и т.д.). Это не ревизия Istio.
- Ревизия Istio (`1-25`, `1-26`) задаётся параметром `--set revision=...` и видна в имени пода (`istiod-1-25-...`) и метке `istio.io/rev=1-25`.

`istioctl proxy-status`:

```text
NAME                   CLUSTER    CDS          LDS          EDS          RDS
details-v1-7cb74d…     Kubernetes SYNCED (12s) SYNCED (12s) SYNCED (0s)  SYNCED (12s)
istio-ingressgateway-… Kubernetes SYNCED (10s) SYNCED (10s) SYNCED (10s) SYNCED (10s)
```

- `NAME` — под и его namespace через точку. В примере выше колонки обрезаны: в полном выводе правее есть ещё `ECDS` (`IGNORED`), `ISTIOD` (под istiod своей ревизии) и `VERSION` (`1.25.2`).
- `CDS`, `LDS`, `EDS`, `RDS` — типы xDS-конфигурации: clusters, listeners, endpoints, routes. `SYNCED` означает, что прокси получил актуальную конфигурацию от istiod. Число в скобках — сколько секунд прошло с последней синхронизации.
- `ECDS` — extended CDS; в курсе не используется, поэтому `IGNORED` — нормально.
- `ISTIOD` — какой под istiod обслуживает данный прокси. По нему видно, на какой ревизии control plane находится под.
- `VERSION` — версия Envoy, 1.25.2.
- Если istiod какой-то ревизии недоступен, прокси этой ревизии могут пропасть из таблицы или показать `NOT SENT`/`STALE`. Это означает проблему с доставкой конфигурации, а не удаление подов: сами поды продолжают работать с последней полученной конфигурацией.

## 1.3. `k1 logs`: контейнеры, прошлые запуски, флаги

В поде с инъекцией два контейнера: приложение и sidecar. Если не указать контейнер, `k1 logs` для такого пода вернёт ошибку:

```text
error: a container name must be specified for pod productpage-v1-5d9c589457-k8wrv,
choose one of: [productpage istio-proxy]
```

Имена контейнеров можно посмотреть так:

```text
$ k1 get pod -n bookinfo productpage-v1-... -o jsonpath='{.spec.containers[*].name}'
productpage istio-proxy
```

```text
$ k1 logs -n bookinfo productpage-v1-... -c productpage --tail=20
$ k1 logs -n bookinfo productpage-v1-... -c istio-proxy --tail=3
```

Полезные флаги `k1 logs`:

| Флаг | Что делает |
|---|---|
| `-c <имя>` | Какой контейнер пода читать: `istio-proxy`, `productpage`, `discovery` (у istiod), и т.д. |
| `-l <селектор>` | Все поды по метке, например `-l app=productpage`. |
| `--prefix` | Добавляет к каждой строке имя пода и контейнера — нужно, когда подов по метке несколько. |
| `--tail=N` | Только последние N строк. |
| `--since=5m` | Только строки за последние 5 минут (можно `10s`, `2h`). |
| `--timestamps` | Добавляет время строки; у access-логов время есть и внутри JSON в `start_time`. |
| `-f` | Следить за логом в реальном времени; выход — `Ctrl+C`. |
| `--previous` | Логи предыдущего запуска контейнера — когда контейнер упал и перезапустился. |

`k1 logs` показывает stdout контейнера с момента его последнего запуска. После рестарта пода старые строки пропадают; то, что было до рестарта, видно только через `--previous` (и только пока контейнер не удалён вместе с подом).

Если под висит в `Init:0/1` или `Init:CrashLoopBackOff`, приложение ещё не запускалось, и его логов нет. Смотреть надо init-контейнер `istio-init` и события пода:

```text
$ k1 describe pod -n bookinfo productpage-v1-... | tail -20
$ k1 logs -n bookinfo productpage-v1-... -c istio-init
```

## 1.4. Логи istiod и аддонов

Логи control plane — про конфигурацию, а не про отдельный запрос. Смотреть их нужно, когда конфигурация не доехала до прокси, прокси её отверг или не синхронизируется:

```text
$ k1 logs -n istio-system deploy/istiod-1-25 -c discovery --tail=100
```

- `deploy/istiod-1-25` — Deployment ревизии `1-25`; контейнер в нём называется `discovery`.
- Ищите `error`, `reject`, `nack` (прокси не принял конфигурацию), сообщения о push.
- Быстрее, чем лог, состояние показывает `istioctl proxy-status`; ошибки конфигурации — `istioctl analyze -n bookinfo`.

У аддонов свои контейнеры; они тоже пишут в stdout пода:

```text
$ k1 get pods -n istio-system
$ k1 logs -n istio-system deploy/prometheus -c prometheus-server --tail=30
$ k1 logs -n istio-system deploy/grafana -c grafana --tail=30
$ k1 logs -n istio-system deploy/kiali -c kiali --tail=30
$ k1 logs -n istio-system deploy/jaeger -c jaeger --tail=30
```

- У пода `prometheus` два контейнера: `prometheus-server` и `prometheus-server-configmap-reload`; без `-c` команда попросит выбрать контейнер.
- В логах Prometheus чаще всего видны ошибки scrape (`context deadline exceeded`, `connection refused`): значит, он не смог забрать метрики с пода или порта.
- Логи Grafana и Kiali — про ошибки доступа к Prometheus и API; логи Jaeger — про приём спанов.
- Если под в `CrashLoopBackOff` или `ImagePullBackOff`, лог может быть пустым: сначала `k1 describe pod` и события (`k1 get events -n istio-system --sort-by=.lastTimestamp`).

---

# 2. Практика 1.2: ревизии, обновление и откат

## 2.1. Проверка стенда

```text
$ k1 get pods -n istio-system
NAME                                    READY   STATUS    RESTARTS   AGE
istiod-...                              1/1     Running   0          ...
istio-ingressgateway-...                1/1     Running   0          ...
istio-egressgateway-...                 1/1     Running   0          ...

$ k1 get pods -n bookinfo
NAME                              READY   STATUS    RESTARTS   AGE
details-v1-...                    2/2     Running   0          ...
productpage-v1-...                2/2     Running   0          ...
ratings-v1-...                    2/2     Running   0          ...
reviews-v1-...                    2/2     Running   0          ...
reviews-v2-...                    2/2     Running   0          ...
reviews-v3-...                    2/2     Running   0          ...
```

- В `istio-system` до перехода на Helm стоит установка через `istioctl`: `istiod`, ingress- и egress-gateway (профиль `demo`).
- Шесть подов bookinfo — это productpage, details, ratings и три версии reviews. Все `2/2`, потому что в каждом есть приложение и `istio-proxy`.

```text
$ istioctl version
client version: 1.25.2
control plane version: 1.25.2
```

Версия клиента должна совпадать с версией control plane. Пока строк control plane нет — Istio ещё не установлен или control plane недоступен.

## 2.2. Удаление старой установки

```text
$ k1 delete namespace bookinfo --wait
namespace "bookinfo" deleted
```

`--wait` заставляет kubectl дождаться фактического удаления namespace. Bookinfo удаляется заранее, чтобы после `istioctl uninstall --purge` не осталось «сирот» — объектов Gateway/VirtualService, ссылающихся на удалённые CRD.

```text
$ istioctl uninstall --purge -y
All Istio resources will be pruned from the cluster
  Removed apps/v1, Kind=Deployment/istiod.istio-system.
  Removed apiextensions.k8s.io/v1, Kind=CustomResourceDefinition/virtualservices.networking.istio.io..
  ...
✔ Uninstall complete
```

- `Removed ...` — список удалённых ресурсов. В нём видны Deployment, Service, ServiceAccount, RBAC, webhook'и и CRD Istio.
- `--purge` удаляет и cluster-scoped ресурсы (CRD, webhook'и, ClusterRole). `-y` — без интерактивного подтверждения.
- `Uninstall complete` — операция завершена.

```text
$ k1 get namespace istio-system --ignore-not-found
NAME           STATUS   AGE
istio-system   Active   ...
```

`--ignore-not-found` не показывает ошибку, если namespace отсутствует. `istioctl uninstall --purge` не удаляет сам namespace `istio-system`, поэтому в лабораторной его удаляют отдельной командой перед созданием нового.

## 2.3. Установка через Helm

```text
$ helm show chart ~/istio-1.25.2/manifests/charts/istio-control/istio-discovery \
    | grep -E '^(name|version|appVersion):'
appVersion: 1.25.2
name: istiod
version: 1.25.2
```

- `name: istiod` — имя чарта.
- `version` и `appVersion` — версия чарта и приложения; должны соответствовать 1.25.2.

```text
$ helm install istio-base ~/istio-1.25.2/manifests/charts/base -n istio-system --wait
...
STATUS: deployed
REVISION: 1
Istio base successfully installed!
```

`istio-base` устанавливает CRD и общие cluster-scoped ресурсы. Его ставят один раз до `istiod`. `--wait` ждёт готовности ресурсов, поэтому команда может выполняться несколько секунд.

```text
$ helm install istiod ... -n istio-system \
    --set revision=1-25 \
    --set meshConfig.accessLogFile=/dev/stdout \
    --set meshConfig.accessLogEncoding=JSON --wait
...
"istiod-1-25" successfully installed!
```

- `revision=1-25` — ревизия Istio; она попадёт в имя Deployment и метку подов.
- `meshConfig.accessLogFile` и `accessLogEncoding` включают access-логи Envoy в JSON. Это настройка control plane, а не отдельного приложения; в работу 2.1 стенд приходит уже с ней.
- Helm-ревизия (в `STATUS/REVISION`) здесь — 1, а ревизия Istio — `1-25`. Это разные вещи.

```text
$ k1 get pods -n istio-system -l app=istiod --show-labels
NAME                                    READY   STATUS    ... LABELS
istiod-1-25-65bf969d9c-cfncv            1/1     Running   ... istio.io/rev=1-25,app=istiod,...
```

- В имени пода видно `istiod-1-25`.
- В LABELS есть `istio.io/rev=1-25`; по этой метке sidecar'ы и namespace'ы понимают, к какой ревизии подключаться.
- `-l app=istiod` фильтрует поды по метке приложения.

```text
$ helm install istio-ingress ~/istio-1.25.2/manifests/charts/gateway ... \
    --set name=istio-ingressgateway --set revision=1-25 --wait
...
"istio-ingressgateway" successfully installed!

$ k1 patch svc istio-ingressgateway -n istio-system --type=json \
    -p '[{"op":"replace","path":"/spec/ports/1/targetPort","value":8080}]'
service/istio-ingressgateway patched
```

`service/... patched` — сервис обновлён. Patch меняет targetPort порта 80 на 8080: bookinfo Gateway слушает 8080, и без этого запросы через ingress возвращали бы 000.

```text
$ source ~/istio-course/scripts/env.sh
$ echo "$INGRESS_HOST"
10.0.2.240
```

`INGRESS_HOST` — внешний адрес ingress gateway из MetalLB. На вашем стенде это может быть `192.168.56.240` или другой адрес из пула; он подставляется в `curl`.

## 2.4. Bookinfo под ревизией 1-25

```text
$ k1 create namespace bookinfo
namespace/bookinfo created
$ k1 label namespace bookinfo istio.io/rev=1-25
namespace/bookinfo labeled
```

Метка `istio.io/rev=1-25` включает автоматическую инъекцию sidecar от конкретной ревизии control plane. Старую метку `istio-injection=enabled` здесь не используют.

```text
$ k1 apply -f ~/istio-1.25.2/samples/bookinfo/platform/kube/bookinfo.yaml -n bookinfo
service/details created
...
deployment.apps/reviews-v3 created
...
$ k1 wait --for=condition=Ready pods --all -n bookinfo --timeout=180s
pod/details-v1-... condition met
...
$ k1 get pods -n bookinfo
```

- `created` — объект создан (при повторном применении может быть `configured` или `unchanged`).
- `condition met` — поды стали Ready.
- `2/2 Running` — приложение и sidecar работают.

```text
$ k1 apply -f ~/istio-1.25.2/samples/bookinfo/networking/bookinfo-gateway.yaml -n bookinfo
gateway.networking.istio.io/bookinfo-gateway created
virtualservice.networking.istio.io/bookinfo created

$ curl -s -o /dev/null -w "%{http_code} %{time_total}\n" \
    "http://$INGRESS_HOST/productpage"
200 0.456
```

- Gateway открывает порт gateway для приложения.
- VirtualService связывает его с сервисом productpage.
- `-o /dev/null` отбрасывает тело ответа, `-w` печатает код и время (`time_total` в секундах).

```text
$ istioctl proxy-status
```

Все поды bookinfo и ingress gateway должны быть `SYNCED`, в колонке `ISTIOD` — `istiod-1-25-...`. Это подтверждает, что sidecar'ы подключены к нужной ревизии control plane.

## 2.5. Вторая ревизия и переключение namespace

```text
$ helm install istiod-1-26 ... --set revision=1-26 ... --wait
...
STATUS: deployed

$ k1 get pods -n istio-system -l app=istiod
NAME                            READY   STATUS    RESTARTS   AGE
istiod-1-25-65bf969d9c-cfncv    1/1     Running   0          47s
istiod-1-26-79c9f5d756-7kxwr    1/1     Running   0          4s
```

Теперь рядом работают две ревизии control plane. Вторая пока никого не обслуживает.

```text
$ k1 create namespace test-revision
$ k1 label namespace test-revision istio.io/rev=1-26
$ k1 apply -f .../bookinfo.yaml -n test-revision
$ k1 wait --for=condition=Ready pods --all -n test-revision --timeout=180s

$ istioctl proxy-status | grep test-revision
details-v1-...test-revision   ... SYNCED ... istiod-1-26-79c9f5d756-7kxwr  1.25.2
...
```

Все поды test-revision в колонке `ISTIOD` показывают `istiod-1-26-...`: они получили sidecar от новой ревизии. Это «канареечный» namespace: сначала новую ревизию проверяют на одном namespace.

```text
$ k1 label namespace bookinfo istio.io/rev=1-26 --overwrite
namespace/bookinfo labeled
$ k1 rollout restart deployment -n bookinfo
deployment.apps/details-v1 restarted
...
$ k1 wait --for=condition=Ready pods --all -n bookinfo --timeout=180s
...
```

- Смена метки namespace **не меняет sidecar в уже существующих подах**.
- `rollout restart` пересоздаёт поды, и инжектор при создании пода добавляет sidecar новой ревизии.
- Во время rolling update в `proxy-status` могут временно присутствовать и старые, и новые поды; дождитесь завершения rollout.

После переключения все поды bookinfo должны показывать `istiod-1-26-...`.

## 2.6. Имитация сбоя и откат

```text
$ k1 scale deployment -n istio-system istiod-1-26 --replicas=0
deployment.apps/istiod-1-26 scaled

$ k1 get pods -n istio-system -l app=istiod
NAME                            READY   STATUS    RESTARTS   AGE
istiod-1-25-65bf969d9c-cfncv    1/1     Running   0          79s
```

Под `istiod-1-26` удалён; осталась только старая ревизия `1-25`.

```text
$ istioctl proxy-status
NAME                                               ... ISTIOD
istio-ingressgateway-...                           ... istiod-1-25-65bf969d9c-cfncv
```

Прокси, которые были подключены к `istiod-1-26`, в этой таблице отсутствуют (или могут быть показаны как `NOT SENT`/`STALE`): их control plane недоступен. Это ожидаемое наблюдение в лабораторной. Поды bookinfo при этом не удалены; они продолжают работать с последней полученной от `istiod-1-26` конфигурацией.

```text
$ k1 label namespace bookinfo istio.io/rev=1-25 --overwrite
$ k1 rollout restart deployment -n bookinfo
$ k1 wait --for=condition=Ready pods --all -n bookinfo --timeout=180s

$ istioctl proxy-status
```

После возврата метки и пересоздания подов все они снова в `SYNCED` и в колонке `ISTIOD` стоит `istiod-1-25-...`.

```text
$ curl -s -o /dev/null -w "%{http_code}\n" "http://$INGRESS_HOST/productpage"
200
```

```text
$ helm uninstall istiod-1-26 -n istio-system --wait
release "istiod-1-26" uninstalled
$ k1 delete namespace test-revision --ignore-not-found
namespace "test-revision" deleted

$ helm list -n istio-system
NAME          NAMESPACE    REVISION UPDATED ... STATUS   CHART          APP VERSION
istio-base    istio-system 1        ...         deployed base-1.25.2    1.25.2
istio-ingress istio-system 1        ...         deployed gateway-1.25.2 1.25.2
istiod        istio-system 1        ...         deployed istiod-1.25.2  1.25.2
```

В финале остаются три Helm-релиза и одна ревизия control plane `1-25`.

---

# 3. Практика 2.1: аддоны, метрики и access-логи

## 3.1. Проверка стенда

```text
$ k1 get pods -n istio-system
NAME                                    READY   STATUS    RESTARTS   AGE
istio-ingressgateway-...                1/1     Running   0          ...
istiod-1-25-...                         1/1     Running   0          ...
```

Аддонов наблюдаемости ещё нет: они не входят в профиль `demo` и не ставятся вместе с Istio.

```text
$ helm ls -n istio-system
NAME          NAMESPACE    REVISION STATUS   CHART          APP VERSION
istio-base    istio-system 1        deployed base-1.25.2    1.25.2
istio-ingress istio-system 1        deployed gateway-1.25.2 1.25.2
istiod        istio-system 2        deployed istiod-1.25.2  1.25.2
```

`istiod` может иметь `REVISION 2`, если установка или обновление выполнялись повторно. Это ревизия релиза Helm, а не ревизия Istio.

```text
$ k1 get pods -n bookinfo
```
Шесть подов bookinfo, каждый `2/2 Running`.

```text
$ echo "$INGRESS_HOST"
10.0.2.240
$ curl -s -o /dev/null -w "%{http_code}\n" "http://$INGRESS_HOST/productpage"
200
```

Пустой `INGRESS_HOST` или `<pending>` у сервиса — повод перезапустить `env.sh` и проверить, что MetalLB выдал адрес. В нормальном состоянии `curl` возвращает 200.

```text
$ ls ~/istio-1.25.2/samples/addons/
README.md  grafana.yaml  jaeger.yaml  kiali.yaml  loki.yaml  prometheus.yaml
```

В этом каталоге лежат готовые манифесты аддонов. Loki в курсе не используется.

## 3.2. Установка аддонов

```text
$ k1 apply -f ~/istio-1.25.2/samples/addons/prometheus.yaml
serviceaccount/prometheus created
configmap/prometheus created
clusterrole.rbac.authorization.k8s.io/prometheus created
...
deployment.apps/prometheus created
```

Аналогично создаются `grafana`, `kiali`, `jaeger`. В выводе `created` — ресурс создан; `configured` — ресурс уже был и обновлён; `unchanged` — изменений нет.

```text
$ k1 wait --for=condition=Available -n istio-system --timeout=300s \
    deployment/prometheus deployment/grafana deployment/kiali deployment/jaeger
deployment.apps/prometheus condition met
deployment.apps/grafana condition met
deployment.apps/kiali condition met
deployment.apps/jaeger condition met
```

`Available` для Deployment означает, что у него есть минимально необходимое число готовых подов. После этого:

```text
$ k1 get pods -n istio-system
NAME                          READY   STATUS    RESTARTS   AGE
grafana-...                   1/1     Running   0          ...
istio-ingressgateway-...       1/1     Running   0          ...
istiod-1-25-...                1/1     Running   0          ...
jaeger-...                     1/1     Running   0          ...
kiali-...                      1/1     Running   0          ...
prometheus-...                 2/2     Running   0          ...
```

- `prometheus 2/2` — это не sidecar Istio, а два контейнера самого аддона: `prometheus-server` и `prometheus-server-configmap-reload`.
- Аддоны работают в namespace `istio-system`, но sidecar в них не инжектится; они не входят в mesh как рабочие нагрузки приложения.
- В первые секунды Kiali может быть `0/1 Running` (readiness probe ещё не прошла); после `wait` и небольшой паузы должен стать `1/1`.
- `RESTARTS` в норме 0.

## 3.3. Prometheus: запросы и смысл результатов

```text
$ istioctl dashboard prometheus --address 0.0.0.0 --browser=false
```

Команда открывает port-forward к Prometheus. В терминале видны строки `Forwarding from ...`, а также строка с адресом и сообщение `skipping opening a browser`. Команда остаётся запущенной; остановить её — `Ctrl+C`.

- `--address 0.0.0.0` — порт слушается на всех интерфейсах admin, чтобы UI был доступен с рабочего места.
- `--browser=false` — не пытаться запускать браузер на сервере.
- В браузере открывается `http://<IP_admin>:9090`, вкладка **Graph**.

Для появления данных нужен трафик. В отдельном терминале:

```text
$ while true; do
    curl -s -o /dev/null -w "%{http_code}\n" "http://$INGRESS_HOST/productpage"
    sleep 1
  done
```

В терминале бегут строки `200`. Это генератор трафика: Prometheus скрейпит метрики каждые 15 секунд, поэтому без запросов графики и запросы могут быть пустыми.

### Запрос 1: сколько запросов получает каждый сервис

```promql
sum(rate(istio_requests_total{reporter="destination"}[1m])) by (destination_service)
```

Пример вывода (значения в запросах в секунду):

```text
destination_service="details.bookinfo.svc.cluster.local"     0.978
destination_service="productpage.bookinfo.svc.cluster.local" 0.958
destination_service="ratings.bookinfo.svc.cluster.local"     0.489
destination_service="reviews.bookinfo.svc.cluster.local"     0.978
```

Как читать:

- `istio_requests_total` — счётчик запросов, который ведёт Envoy.
- `reporter="destination"` — счётчик записан на стороне прокси-получателя (destination). Есть и `reporter="source"` — на стороне отправителя.
- `destination_service` — к какому сервису был запрос.
- `rate(...[1m])` — среднее число запросов в секунду за последнюю минуту. Именно поэтому значения примерно равны интенсивности генератора (1 запрос/с).
- `sum ... by (destination_service)` — суммирует все серии (по подам, кодам и т.д.) и оставляет группировку по сервису.
- `ratings` может быть меньше остальных: до ratings доходят только запросы от reviews v2/v3, а reviews v1 ratings не вызывает.

### Запрос 2: ошибки 5xx

```promql
sum(rate(istio_requests_total{reporter="destination",response_code=~"5.."}[5m]))
  by (destination_service)
```

Пример здорового состояния:

```text
destination_service="reviews.bookinfo.svc.cluster.local" 0
```

`response_code=~"5.."` — регулярное выражение: коды, начинающиеся с 5 (500, 502, 503…). `0` или пустой результат — в здоровом mesh ошибок нет. Если строка появилась — смотрите, у какого сервиса ошибка и в каком количестве запросов в секунду.

Важно: метрика агрегируется и скрейпится периодически. После единичной ошибки строка может появиться не мгновенно. Access-лог показывает конкретный запрос сразу, а метрика — сколько таких запросов было за окно.

### Запрос 3: p99 задержки

```promql
histogram_quantile(0.99, sum(rate(istio_request_duration_milliseconds_bucket[5m]))
  by (le, destination_service))
```

Пример вывода (миллисекунды):

```text
destination_service="details.bookinfo.svc.cluster.local"      4.96
destination_service="productpage.bookinfo.svc.cluster.local"  67.0
destination_service="ratings.bookinfo.svc.cluster.local"      8.4
destination_service="reviews.bookinfo.svc.cluster.local"      23.88
```

- `*_bucket` — гистограмма: счётчики по корзинам длительности.
- `le` — верхняя граница корзины; `histogram_quantile` по этим счётчикам вычисляет процентиль.
- p99 — 99% запросов были не медленнее указанного значения.
- `productpage` в примере около 67 мс; это нормально для страницы, которая собирает данные нескольких сервисов.
- p99 чувствителен к «хвостам» и окну. Если в последние 5 минут попал единичный таймаут, p99 может быть высоким, даже если большинство запросов быстрые. Для сравнения смотрите p50/p90 и окно.

### Запрос 4: метрики control plane

```promql
pilot_xds
```

Пример вывода:

```text
version="1.25.2"                7
version="65536.65536.65536"     0
```

- `pilot_xds` — gauge: сколько прокси подключено к istiod. Значение 7 в примере = 6 подов bookinfo + ingress gateway.
- Вторая серия (`version="65536.65536.65536"`, значение 0 в примере) — служебная; для оценки числа прокси ориентируйтесь на серию с реальной версией или на `sum(pilot_xds)`.

```promql
sum by (type) (rate(pilot_xds_pushes[5m]))
```

Пример вывода:

```text
type="cds"  0
type="lds"  0
type="rds"  0
type="eds"  0.06
type="istio.io/debug/syncz" 0
```

- Это скорость отправки конфигураций прокси по типам xDS: CDS — clusters, LDS — listeners, RDS — routes, EDS — endpoints.
- В спокойном состоянии почти все значения близки к нулю; EDS может быть ненулевым из-за периодических обновлений endpoints.
- Prometheus может вывести предупреждение, что имя метрики не заканчивается на `_total`; это информационное сообщение, запрос при этом работает.

### Дополнительно: p90 по всему mesh

```promql
histogram_quantile(0.9, sum(rate(istio_request_duration_milliseconds_bucket[5m])) by (le))
```

Пример: `21.6` (мс). p90 — 90% запросов укладываются в это время. Сравнивая p90 и p99, видно «хвост»: большинство запросов быстрые, но 1% самых медленных может занимать заметно больше времени. SLA «99% запросов быстрее 300 мс» — это условие p99 ≤ 300 мс.

Сводка по метрикам:

| Метрика | Что показывает |
|---|---|
| `istio_requests_total` | Счётчик HTTP-запросов; с `reporter`, `destination_service`, `response_code`, `source_workload` и др. |
| `istio_request_duration_milliseconds_*` | Гистограмма длительности запросов; из неё считается p50/p90/p99. |
| `istio_request_bytes`, `istio_response_bytes` | Размеры запросов и ответов. |
| `pilot_xds` | Сколько прокси подключено к istiod. |
| `pilot_xds_pushes` | Сколько конфигураций (по типам xDS) отправлено. |
| `pilot_xds` и `pilot_xds_pushes` | Используются для контроля состояния control plane, а не приложения. |

## 3.4. Access-логи Envoy

Включение через установку control plane:

```text
$ helm upgrade istiod ~/istio-1.25.2/manifests/charts/istio-control/istio-discovery \
    -n istio-system --reuse-values \
    --set meshConfig.accessLogFile=/dev/stdout \
    --set meshConfig.accessLogEncoding=JSON --wait
Release "istiod" has been upgraded. Happy Helming!
STATUS: deployed
REVISION: 2
```

- `STATUS: deployed` — обновление прошло.
- `REVISION: 2` — Helm-ревизия релиза увеличилась; это не ревизия Istio.
- `--reuse-values` сохраняет ранее заданные параметры, включая ревизию и настройки.

Проверка:

```text
$ k1 get configmap -n istio-system -o yaml | grep -A3 accessLog
      accessLogEncoding: JSON
      accessLogFile: /dev/stdout
```

Параметры находятся в MeshConfig (ConfigMap `istio` в namespace `istio-system`); `istiod` раздаёт их прокси через xDS. Новые access-логи не требуют перезапуска подов приложения.

Чтение логов:

```text
$ k1 logs -n bookinfo -l app=productpage -c istio-proxy --tail=3
```

- `k1 logs` читает stdout контейнера.
- `-l app=productpage` выбирает поды по метке; `-c istio-proxy` — именно контейнер sidecar (логи приложения — в контейнере приложения: он называется по имени сервиса — `productpage`, `details`, `reviews` или `ratings`).
- `--tail=3` — последние три строки. Если по метке найдено несколько подов, `kubectl` выведет строки от каждого.
- Каждая строка — один HTTP-запрос через прокси.

Пример входящего запроса в productpage:

```json
{"authority":"10.0.2.240","bytes_received":0,"bytes_sent":9429,"duration":13,"method":"GET","path":"/productpage","protocol":"HTTP/1.1","request_id":"d11e9e9b-452d-9bbf-866e-2f3af2f89048","requested_server_name":"outbound_.9080_._.productpage.bookinfo.svc.cluster.local","response_code":200,"response_code_details":"via_upstream","response_flags":"-","route_name":"default","start_time":"2026-12-14T17:53:27.270Z","upstream_cluster":"inbound|9080||","upstream_host":"10.233.102.157:9080","upstream_local_address":"127.0.0.6:47549","upstream_service_time":"13","user_agent":"curl/8.18.0","x_forwarded_for":"192.168.56.101"}
```

Пример исходящего запроса из productpage в reviews:

```json
{"authority":"reviews:9080","bytes_received":0,"bytes_sent":358,"duration":3,"method":"GET","path":"/reviews/0","protocol":"HTTP/1.1","request_id":"d11e9e9b-452d-9bbf-866e-2f3af2f89048","response_code":200,"response_code_details":"via_upstream","response_flags":"-","route_name":"default","start_time":"2026-12-14T17:53:27.278Z","upstream_cluster":"outbound|9080||reviews.bookinfo.svc.cluster.local","upstream_host":"10.233.102.165:9080","upstream_local_address":"10.233.102.157:47224","upstream_service_time":"3","user_agent":"curl/8.18.0"}
```

Ключевые поля:

| Поле | Что означает |
|---|---|
| `start_time` | Время начала запроса, UTC. |
| `method`, `path`, `protocol` | Метод, путь и протокол: `GET /productpage HTTP/1.1`. |
| `authority` | Заголовок Host. Для запроса в gateway это `$INGRESS_HOST`, для внутреннего вызова — имя сервиса с портом. |
| `request_id` | Идентификатор запроса (`x-request-id`). Один и тот же на всех хопах одного запроса: по нему связаны входящая и исходящая строки, а также спан в Jaeger. |
| `response_code` | Итоговый HTTP-код: `200` — норма, `503` — ошибка, `0` — Envoy не получил ответа из-за обрыва соединения. |
| `response_code_details` | Подробность: `via_upstream` — ответ пришёл от upstream; `no_healthy_upstream` — нет здоровых endpoints; `downstream_remote_disconnect` — клиент разорвал соединение. |
| `response_flags` | Короткий флаг: `-` — без особенностей, `UH` — no healthy upstream, `DC` — downstream connection terminated, `DI` — delay injected. |
| `upstream_cluster` | Куда пошёл запрос: `inbound\|9080\|\|` — к локальному приложению, `outbound\|9080\|\|reviews...` — к сервису reviews. |
| `upstream_host` | IP:port выбранного upstream-пода. `null`, если запрос не ушёл (например, нет endpoints). |
| `upstream_local_address` | Исходный адрес:port sidecar для соединения к upstream; `null`, если соединения не было. |
| `upstream_service_time` | Время, которое запрос провёл на upstream (мс), без учёта задержек, вставленных клиентским Envoy. |
| `duration` | Полная длительность запроса с точки зрения Envoy (мс), включая задержки и ожидание. |
| `downstream_local_address` | Локальный адрес:port, на который пришло соединение. |
| `downstream_remote_address` | Адрес клиента, как его видит Envoy. |
| `x_forwarded_for` | Цепочка X-Forwarded-For (может быть `null`). |
| `bytes_received`, `bytes_sent` | Размер тела запроса и ответа в байтах. |
| `route_name` | Имя маршрута Envoy; у маршрутов bookinfo это `default`. |
| `requested_server_name` | SNI/TLS-имя (при mTLS Istio подставляет имя сервиса); может быть `null`. |
| `connection_termination_details` | Детали завершения соединения; обычно `null`. |
| `upstream_transport_failure_reason` | Причина транспортной ошибки до upstream; обычно `null`. |

Что важно видеть в нормальном логе:

- `inbound|9080||` — запрос пришёл **в** productpage; `outbound|...|reviews...` — productpage сам вызвал reviews.
- `response_code: 200`, `response_flags: "-"`, `response_code_details: "via_upstream"` — запрос успешно дошёл до приложения и вернулся.
- `request_id` на входящем и исходящем запросах один и тот же.
- `duration` и `upstream_service_time` могут различаться: первое — сколько запрос шёл через Envoy, второе — сколько занял сам upstream.

## 3.5. Grafana и Kiali

```text
$ istioctl dashboard grafana --address 0.0.0.0 --browser=false
```

Открывается port-forward к Grafana; в браузере — `http://<IP_admin>:3000`. Демо-аддон использует логин/пароль `admin` / `admin` (при входе предложит сменить пароль; для учебного стенда можно пропустить).

Дашборды Istio:

- **Istio Mesh Dashboard** — сводка по сервисам mesh: RPS, задержки p50/p90/p99.
- **Istio Service Dashboard** — детальный график выбранного сервиса.
- **Istio Workload Dashboard** — метрики конкретной рабочей нагрузки (пода).
- **Istio Control Plane Dashboard** — метрики istiod: подключённые прокси, время сходимости конфигурации, ошибки push.

Grafana — это UI поверх Prometheus: дашборды показывают те же метрики, которые вы запрашивали PromQL.

```text
$ istioctl dashboard kiali --address 0.0.0.0 --browser=false
```

UI Kiali: `http://<IP_admin>:20001/kiali`; демо-аддон настроен на анонимный вход.

- В меню выберите namespace `bookinfo` и откройте **Graph**.
- Узлы графа — сервисы/версии (productpage, details, ratings, reviews v1/v2/v3), рёбра — вызовы между ними.
- На рёбрах видны RPS и проценты ошибок.
- Клик по узлу открывает панель с метриками этой ноды.
- В разделе **Istio Config** виден список объектов Istio в namespace (Gateway, VirtualService и т.д.).

Kiali использует метрики из Prometheus и данные Kubernetes/Istio API; он не заменяет Prometheus, а показывает их в виде топологии.

## 3.6. Проверка результата

```text
$ k1 get pods -n istio-system | grep -E "prometheus|grafana|kiali|jaeger" | wc -l
4
```

`grep` оставляет строки с именами аддонов, `wc -l` считает строки. Ожидается 4 — по одному поду каждого аддона.

```text
$ k1 get configmap -n istio-system -o yaml | grep -A3 accessLog
      accessLogEncoding: JSON
      accessLogFile: /dev/stdout
```

В MeshConfig видны оба параметра access-логов.

```text
$ k1 logs -n bookinfo -l app=productpage -c istio-proxy --tail=1 | grep -c response_code
1
```

`grep -c` выводит число строк, содержащих `response_code`. Если в последней строке есть это поле, значит, прокси действительно пишет access-логи.

---

# 4. Практика 2.2: трейсинг и разбор деградации

## 4.1. Проверка стенда

```text
$ k1 get pods -n istio-system
```
`istiod-1-25`, ingress gateway и четыре аддона (prometheus, grafana, kiali, jaeger) в статусе Running.

```text
$ k1 get telemetry -n istio-system
No resources found in istio-system namespace.
```

Объектов `Telemetry` ещё нет, значит трейсинг не включён. Это ожидаемое состояние до шага включения.

```text
$ k1 get pods -n bookinfo
```
Шесть подов bookinfo, каждый `2/2 Running`.

```text
$ curl -s -o /dev/null -w "%{http_code}\n" "http://$INGRESS_HOST/productpage"
200
```

## 4.2. Включение трейсинга

```text
$ helm upgrade istiod ... --reuse-values \
    --set meshConfig.enableTracing=true \
    --set meshConfig.extensionProviders[0].name=jaeger \
    --set meshConfig.extensionProviders[0].zipkin.service=zipkin.istio-system.svc.cluster.local \
    --set meshConfig.extensionProviders[0].zipkin.port=9411 --wait
...
STATUS: deployed
```

Проверка:

```text
$ k1 get configmap -n istio-system -o yaml | grep -A6 extensionProviders
      extensionProviders:
      - name: jaeger
        zipkin:
          port: 9411
          service: zipkin.istio-system.svc.cluster.local
```

- `extensionProviders` описывает, **куда и по какому протоколу** прокси отправляют спаны.
- `name: jaeger` — произвольное имя провайдера, по нему на него ссылается объект Telemetry.
- `zipkin.port: 9411`, `service: zipkin...` — Jaeger из демо-аддона принимает Zipkin API на этом сервисе.
- Наличие провайдера само по себе спаны не включает.

```text
$ k1 apply -f - <<'EOF'
apiVersion: telemetry.istio.io/v1
kind: Telemetry
metadata:
  name: mesh-default
  namespace: istio-system
spec:
  tracing:
    - providers:
        - name: jaeger
      randomSamplingPercentage: 100.0
EOF
telemetry.telemetry.istio.io/mesh-default created

$ k1 get telemetry -n istio-system
NAME           AGE
mesh-default   0s
```

- `Telemetry` в namespace `istio-system` (корневой namespace mesh) действует на весь mesh.
- `providers.name: jaeger` ссылается на провайдер из `extensionProviders`.
- `randomSamplingPercentage: 100.0` — сэмплируется каждый запрос. Значение по умолчанию 1%; на учебном стенде с малым трафиком при 1% трейсов почти не будет. В production обычно берут 1–5%, а для разбора инцидента временно поднимают sampling.

## 4.3. Первый трейс в Jaeger

```text
$ istioctl dashboard jaeger --address 0.0.0.0 --browser=false
```

Port-forward открывает UI на порту 16686. У демо-аддона UI живёт по пути `/jaeger`: `http://<IP_admin>:16686/jaeger`.

В UI:

1. Выберите Service → `productpage.bookinfo`.
2. Нажмите **Find Traces**, откройте свежий трейс.
3. В трейсе видно дерево спанов.

Пример нормального трейса (8 спанов):

| Сервис | Операция | Длительность | Тип |
|---|---|---:|---|
| istio-ingressgateway | productpage:9080/productpage | 21.3 мс | client (корень) |
| productpage | productpage:9080/productpage | 20.0 мс | server |
| productpage | details:9080/* | 1.9 мс | client |
| details | details:9080/* | 1.2 мс | server |
| productpage | reviews:9080/* | 8.5 мс | client |
| reviews | reviews:9080/* | 7.9 мс | server |
| reviews | ratings:9080/* | 1.4 мс | client |
| ratings | ratings:9080/* | 0.7 мс | server |

- **span** — операция с началом, концом и атрибутами.
- `span.kind=client` — спан создан на стороне отправителя, `server` — на стороне получателя. Поэтому на одном ребре обычно два спана.
- Связи `CHILD_OF` образуют дерево: ingress → productpage → details/reviews → ratings.
- `process.serviceName` в Jaeger показывает сервис, создавший спан.
- Длительность в API Jaeger хранится в микросекундах; в UI отображается в человекочитаемом виде.

Поля трейса:

| Поле | Значение |
|---|---|
| `traceID` | Общий идентификатор запроса через все сервисы. |
| `spanID` | Идентификатор отдельной операции. |
| `references` | Родительский спан (`CHILD_OF`); по ним строится дерево. |
| `operationName` | Обычно `host:port/path`; в примере — `reviews.bookinfo.svc.cluster.local:9080/*`. |
| `duration` | Длительность спана (в API — микросекунды). |
| `tags.span.kind` | `client` или `server`. |
| `tags.http.status_code` | HTTP-код, который видит спан. |
| `tags.error` | `true` — операция помечена ошибкой. |
| `tags.guid:x-request-id` | Тот же `request_id`, что в access-логе Envoy. |

## 4.4. Инцидент 1: у reviews пропали endpoints

Действия лабораторной:

```text
$ k1 scale deployment -n bookinfo reviews-v1 --replicas=0
deployment.apps/reviews-v1 scaled
$ k1 scale deployment -n bookinfo reviews-v2 --replicas=0
deployment.apps/reviews-v2 scaled
$ k1 scale deployment -n bookinfo reviews-v3 --replicas=0
deployment.apps/reviews-v3 scaled
$ k1 wait --for=delete pod -l app=reviews -n bookinfo --timeout=120s
pod/reviews-v1-... condition met
pod/reviews-v2-... condition met
pod/reviews-v3-... condition met
```

`scaled` — Deployment обновлён, желаемое число реплик стало 0. `condition met` у `wait --for=delete` — поды удалены. Сам сервис `reviews` продолжает существовать, но за ним нет endpoints.

```text
$ k1 get endpoints -n bookinfo reviews
NAME      ENDPOINTS   AGE
reviews   <none>      8m53s
```

`<none>` в колонке ENDPOINTS — у сервиса нет готовых pod-адресов, на которые можно маршрутизировать запрос. На Kubernetes 1.33+ рядом может появиться предупреждение о deprecation v1 Endpoints; команда при этом показывает те же данные, что и EndpointSlice.

```text
$ curl -s "http://$INGRESS_HOST/productpage" | grep -o "Error fetching product reviews"
Error fetching product reviews

$ curl -s -o /dev/null -w "%{http_code}\n" "http://$INGRESS_HOST/productpage"
200
```

Productpage отдаёт страницу с кодом 200, но её блок отзывов не загрузился: ошибка произошла внутри, на ребре productpage → reviews, и приложение её обработало. **Код 200 на входе не означает, что все внутренние вызовы успешны.**

Access-лог productpage:

```text
$ k1 logs -n bookinfo -l app=productpage -c istio-proxy --tail=20 | grep 503
```

Типичная строка:

```json
{"authority":"reviews:9080","bytes_received":0,"bytes_sent":19,"duration":0,"method":"GET","path":"/reviews/0","protocol":"HTTP/1.1","request_id":"1ac1ecb5-ba02-9c1a-b46d-978840f11c3a","response_code":503,"response_code_details":"no_healthy_upstream","response_flags":"UH","route_name":"default","upstream_cluster":"outbound|9080||reviews.bookinfo.svc.cluster.local","upstream_host":null,"upstream_local_address":null,"upstream_service_time":null}
```

Читаем:

- `path: /reviews/0`, `upstream_cluster: outbound|...|reviews...` — productpage пытался вызвать reviews.
- `response_code: 503` — ошибка.
- `response_flags: UH`, `response_code_details: no_healthy_upstream` — у кластера нет здоровых upstream-ов; ответ сгенерировал Envoy, а не приложение reviews.
- `duration: 0`, `upstream_host: null`, `upstream_service_time: null` — запрос никуда не ушёл.
- `bytes_sent: 19` — тело ошибки, сформированное Envoy.

В Prometheus:

```promql
sum(rate(istio_requests_total{response_code="503"}[5m])) by (destination_service_name)
```

В выводе должна появиться строка сервиса `reviews` со значением больше нуля. Если сразу после инцидента видно `0` или пусто, это может быть из-за задержки скрейпа и окна `rate`; через один-два интервала скрейпа значение появится.

В Jaeger свежий трейс productpage:

- спан вызова reviews помечен ошибкой и кодом 503;
- длительность этого спана — единицы миллисекунд;
- спанов самого reviews в дереве нет: запрос не дошёл до приложения;
- в одном трейсе может быть два клиентских спана reviews с 503 (две попытки productpage), серверных спанов reviews при этом нет.

Восстановление:

```text
$ k1 scale deployment -n bookinfo reviews-v1 --replicas=1
$ k1 scale deployment -n bookinfo reviews-v2 --replicas=1
$ k1 scale deployment -n bookinfo reviews-v3 --replicas=1
$ k1 wait --for=condition=Ready pods -l app=reviews -n bookinfo --timeout=180s
pod/reviews-v1-... condition met
pod/reviews-v2-... condition met
pod/reviews-v3-... condition met
```

```text
$ curl -s "http://$INGRESS_HOST/productpage" | grep -c "Error fetching"
0
```

`grep -c` печатает число строк с совпадением. `0` — текста ошибки на странице больше нет.

## 4.5. Инцидент 2: задержка на ребре reviews → ratings

```text
$ k1 scale deployment -n bookinfo reviews-v1 --replicas=0
$ k1 scale deployment -n bookinfo reviews-v3 --replicas=0
$ k1 get pods -n bookinfo -l app=reviews
NAME                          READY   STATUS    RESTARTS   AGE
reviews-v2-75f6b97897-p6j7w   2/2     Running   0          2m
```

Остаётся одна версия reviews, чтобы результат не зависел от того, какой под ответил (v1 не вызывает ratings, v3 и v2 ведут себя по-разному).

Создание VirtualService с задержкой:

```text
$ k1 apply -f - <<'EOF'
apiVersion: networking.istio.io/v1
kind: VirtualService
metadata:
  name: ratings-delay
  namespace: bookinfo
spec:
  hosts:
  - ratings
  http:
  - fault:
      delay:
        fixedDelay: 7s
        percentage:
          value: 100
    route:
    - destination:
        host: ratings
EOF
virtualservice.networking.istio.io/ratings-delay created
```

- `hosts: [ratings]` — правило применяется к запросам, адресованным сервису ratings в namespace bookinfo.
- `fault.delay.fixedDelay: 7s` — вставить задержку 7 секунд.
- `percentage.value: 100` — для 100% запросов.
- `route` указывает, куда после задержки отправить запрос.
- Задержку вставляет sidecar на стороне отправителя (reviews) до отправки запроса в ratings.

Замер:

```text
$ for i in 1 2 3; do
    curl -s -o /dev/null -w "%{time_total}\n" "http://$INGRESS_HOST/productpage"
  done
6.028
6.026
6.021
```

Почему около 6 секунд, хотя задержка 7 секунд: productpage ждёт ответ от reviews не дольше 3 секунд и делает один повтор. 3 + 3 = 6 секунд, после чего показывает ошибку в блоке отзывов. Это особенность bookinfo, а не стенда.

```text
$ curl -s "http://$INGRESS_HOST/productpage" | grep -c "Error fetching"
1
```

Блок отзывов сломан, хотя pod reviews-v2 жив. Ошибка здесь — таймаут приложения productpage, а не 503 от прокси.

Проверка конфигурации:

```text
$ k1 get virtualservice -n bookinfo
NAME            GATEWAYS               HOSTS         AGE
bookinfo        ["bookinfo-gateway"]   ["*"]         10m
ratings-delay                          ["ratings"]   29s

$ k1 get virtualservice -n bookinfo ratings-delay -o yaml
spec:
  hosts:
  - ratings
  http:
  - fault:
      delay:
        fixedDelay: 7s
        percentage:
          value: 100
    route:
    - destination:
        host: ratings
```

У `ratings-delay` пустая колонка GATEWAYS: это не ingress-маршрут, а правило для внутреннего вызова. `hosts: ["ratings"]` — к каким адресатам применяется.

В Jaeger сортируйте трейсы по Duration (самый долгий сверху). В трейсе:

| Сервис / ребро | Длительность | Что означает |
|---|---:|---|
| istio-ingressgateway → productpage | ~6 с | Запрос пользователя |
| productpage server | ~6 с | Productpage ждал reviews с повтором |
| productpage → reviews | ~3 с, два спана, `error=true` | Две попытки productpage, обе оборваны его таймаутом |
| reviews → ratings | ~7 с, два спана | Вставленная fault-задержка 7 с |
| ratings server | ~0.8 мс | Сам ratings отвечает быстро |

Вывод: время уходит на ребре reviews → ratings, но не из-за ratings, а из-за правила VirtualService. Трейс показывает **где**, конфигурация (`get virtualservice ... -o yaml`) — **почему**.

Дополнительно по access-логам этого инцидента:

- На стороне productpage у вызова reviews: `duration` ≈ 3000 мс, `response_code: 0`, `response_flags: DC`, `response_code_details: downstream_remote_disconnect`. Это означает, что приложение productpage разорвало соединение по таймауту, не дождавшись ответа.
- На стороне reviews у вызова ratings: `duration` ≈ 7000 мс, `upstream_service_time` ≈ 1–2 мс, `response_flags: DI`, `response_code: 200`. Флаг `DI` = delay injected; время 7 с вставил Envoy до обращения к ratings.

Уборка:

```text
$ k1 delete virtualservice -n bookinfo ratings-delay
virtualservice.networking.istio.io "ratings-delay" deleted
$ k1 scale deployment -n bookinfo reviews-v1 --replicas=1
$ k1 scale deployment -n bookinfo reviews-v3 --replicas=1
$ k1 wait --for=condition=Ready pods -l app=reviews -n bookinfo --timeout=180s
```

Проверка:

```text
$ k1 get telemetry -n istio-system
NAME           AGE
mesh-default   ...

$ k1 get virtualservice -n bookinfo
NAME       GATEWAYS               HOSTS   AGE
bookinfo   ["bookinfo-gateway"]   ["*"]   ...

$ curl -s -o /dev/null -w "%{time_total} %{http_code}\n" "http://$INGRESS_HOST/productpage"
0.035 200
```

- В `telemetry` остаётся `mesh-default` — трейсинг включён и остаётся включённым.
- В `virtualservice` остаётся только `bookinfo` — тестовое правило `ratings-delay` удалено.
- Время ответа снова меньше 0.5 с, код 200, в Jaeger продолжают появляться свежие трейсы productpage.

## 4.6. Важное наблюдение о трейсах при обрыве

Если смотреть на самый долгий трейс инцидента 2, можно увидеть общую длительность трейса около 10 секунд, хотя корневой запрос productpage занимает около 6 секунд.

Это нормально: productpage перестал ждать через 3 + 3 секунды, но дочерние спаны `reviews → ratings` второго повтора продолжают существовать и завершаются позже. Jaeger показывает все завершившиеся спаны трейса, включая фоновую работу после того, как пользователь уже получил ответ с ошибкой.

Для ответа на вопрос «сколько ждал пользователь» ориентируйтесь на корневой спан (или на `curl -w "%{time_total}"`), а на разбор «где ушло время» — на длительности дочерних спанов и их флаги.

---

# 5. Справочник

## 5.1. Флаги ответа Envoy

| Флаг | Расшифровка | Что означает в разборе |
|---|---|---|
| `-` | нет флагов | Запрос обработан обычным образом. |
| `UH` | no healthy upstream | У кластера нет здоровых upstream-ов; ответ 503 сгенерировал Envoy. Смотреть endpoints и поды. |
| `DC` | downstream connection terminated | Клиент разорвал соединение до получения ответа. Часто это таймаут приложения. |
| `DI` | delay injected | Вставлена задержка fault-фильтром (VirtualService с `fault.delay`). |
| `UF` | upstream connection failure | Не удалось подключиться к upstream. Смотреть сеть, порт, upstream_host. |
| `NR` | no route | Нет маршрута для запроса; смотреть VirtualService/Gateway. |
| `UT` | upstream request timeout | Бэкенд не ответил за отведённый timeout; ответ 504 сгенерировал Envoy. |
| `UO` | upstream overflow | Сработал circuit breaking (лимит соединений/запросов), запрос отброшен; смотреть DestinationRule и `connectionPool`. |
| `UC` | upstream connection termination | Соединение с upstream оборвалось до получения ответа. |
| `URX` | upstream retry limit exceeded | Исчерпан лимит повторов запроса. |
| `FI` | fault injected | Ответ подменён или оборван fault-фильтром (`fault.abort`). |

## 5.2. Коды ответа и response_code_details

| Сочетание | Что произошло |
|---|---|
| `200`, `via_upstream`, `-` | Запрос дошёл до приложения, ответ успешно вернулся. |
| `503`, `no_healthy_upstream`, `UH` | У сервиса нет endpoints; ответил Envoy. |
| `503`, `via_upstream`, `-` | 503 вернуло само приложение (или вышестоящий сервис), Envoy лишь передал ответ. |
| `0`, `downstream_remote_disconnect`, `DC` | Ответа не было: клиент разорвал соединение раньше, чем пришёл ответ. |
| `200`, `via_upstream`, `DI` | Запрос успешно выполнен, но перед отправкой была вставлена задержка. |

## 5.3. Что показывают три сигнала наблюдаемости

| Сигнал | Что показывает | Когда использовать |
|---|---|---|
| Access-лог Envoy | Один конкретный запрос: путь, код, флаги, длительность, upstream. | Известен пострадавший запрос/пользователь; нужно понять, что произошло именно с ним. |
| Метрики Prometheus | Агрегаты по всем запросам: RPS, ошибки, p50/p90/p99; состояние control plane. | Нужно оценить масштаб, найти сервис/окно с проблемой. |
| Трейсы Jaeger | Дерево спанов одного запроса и время на каждом ребре. | Нужно понять, где именно ушло время или где возникла ошибка. |
| Конфигурация Istio | VirtualService, DestinationRule, Telemetry, endpoints. | Нужно понять причину: например, `fault.delay` или отсутствие endpoints. |

Связь между сигналами: `request_id` в access-логе = `guid:x-request-id` в спане; `traceID` объединяет спаны; метрики агрегируют те же запросы с теми же лейблами (`destination_service`, `response_code` и т.д.).

## 5.4. Быстрые команды для связи сигналов

- Найти строки с конкретным кодом: `k1 logs ... | grep '"response_code":503'`.
- Найти конкретный запрос по `request_id`: `k1 logs ... | grep '<request_id>'`.
- Только неуспешные ответы: `k1 logs ... | grep -v '"response_code":200'`.
- Компактная таблица из JSON (jq есть на admin):
  `k1 logs -n bookinfo -l app=productpage -c istio-proxy --tail=200 | jq -r '[.start_time,.method,.path,.response_code,.response_flags,.duration,.upstream_cluster] | @tsv'`.
- Посмотреть, какие поды и в каком состоянии: `k1 get pods -n <namespace> -o wide`.
- Посмотреть endpoints сервиса: `k1 get endpoints -n <namespace> <service>`.
- Посмотреть VirtualService: `k1 get virtualservice -n <namespace> <name> -o yaml`.
- Посмотреть Telemetry: `k1 get telemetry -n istio-system -o yaml`.
- Проверить, куда прокси получил конфигурацию: `istioctl proxy-status`.
- Проверить конфигурацию на ошибки: `istioctl analyze -n bookinfo`.

## 5.5. Частые обозначения в выводе

- `status: success`, `data.result` в ответе Prometheus API — запрос выполнен; сами значения лежат в `value[1]`.
- `Empty query result` в UI Prometheus — за запрошенное окно и фильтры нет данных. Проверьте, есть ли трафик, прошёл ли скрейп и верны ли лейблы.
- `<none>` в колонке ENDPOINTS — у сервиса нет готовых pod-адресов (см. `k1 get endpoints`).
- `condition met` в `k1 wait` — условие выполнено (Ready, Available, deleted).
- `created` / `configured` / `unchanged` в `kubectl apply` — объект создан / обновлён / не изменён.
- `No resources found in <namespace> namespace.` — объектов такого типа в namespace нет; это не ошибка команды, а пустой список.

---

**Короткая формула разбора:**

1. `k1 get pods`, `k1 get endpoints`, `k1 get virtualservice` — что есть в кластере и в каком состоянии.
2. `k1 logs -c istio-proxy` — что произошло с конкретным запросом, ищите `response_code`, `response_flags`, `response_code_details`, `duration`, `upstream_service_time`.
3. Prometheus / Grafana — насколько это массово и в каком окне времени.
4. Jaeger — по какому ребру и сколько шло время; `client`/`server`, `error`, `http.status_code`.
5. Вернуться к конфигурации — VirtualService, Telemetry, endpoints — и объяснить причину.
