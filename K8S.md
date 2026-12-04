# Лабораторна №7. Wishlist у k3d

## Запуск

Потрібні працюючий Linux-рушій Docker, k3d v5.8.3, kubectl v1.31.5, Bash, OpenSSL і curl. На Windows команди запускаються в Git Bash. Для GitHub Actions Docker уже доступний на Linux-раннері.

```bash
bash k8s/up.sh
bash k8s/down.sh
```

UI відкривається на http://wishlist.localhost:8080. API доступний на http://api.wishlist.localhost:8080/health. Якщо потрібне локальне зіставлення імен, додайте `127.0.0.1 wishlist.localhost api.wishlist.localhost` у hosts. Для перевірки без редагування hosts можна використати `curl -H 'Host: api.wishlist.localhost' http://127.0.0.1:8080/health`.

## Ресурси й конфігурація

```text
браузер → k3d load balancer :8080 → Traefik
                                      ├─ Service ui → UI (Nginx)
                                      └─ Service api → API × 2
                                                          ├─ Service postgres → StatefulSet → PVC local-path
                                                          └─ Service redis → Deployment
                              Job міграції → Service postgres
```

`up.sh` створює один server і два agents, застосовує три групи Kustomize по черзі та виводить час до успішного HTTP-запиту. Створює Secret у namespace `wishlist` зі випадково згенерованим паролем і ключем підпису. На повторному запуску використовує існуючий Secret. Конфігурація без секретів міститься в ConfigMap. Образи з GHCR використовують SHA-теги успішних CI-збірок Лаб. 6. Якщо доступ до образів зміниться на приватний, створіть registry Secret у тому самому namespace і задайте `imagePullSecrets` для UI, API і Job.

Postgres використовує образ гілки 16, як у Compose репозиторію. Runbook Лаб. 6 вимагає окремо звірити major із Neon через `SHOW server_version`; фактичну версію керованої бази ще треба підтвердити. PostgreSQL прив'язується до одного з двох агентів. PVC переживає видалення пода. `kubectl get pv -o yaml` показує шлях локального тому й прив'язку до ноди. Якщо агент надовго недоступний, інший агент не матиме його локальних файлів. Для продакшна керована база спрощує резервні копії та відновлення після втрати ноди. Redis тут можна лишити в кластері, бо кеш відновлюється з бази.

Liveness звертається до `/openapi.json` і перевіряє, що HTTP-процес відповідає. Readiness запускає `SELECT 1`, бо API потрібна база для обробки запитів. Недоступний Redis дозволяє API працювати в деградованому режимі. Обраний у Лаб. 6 UI-образ генерує `runtime-config.js` при запуску Nginx. У k3d достатньо передати `VITE_API_BASE` з ConfigMap. SPA fallback у Nginx обслуговує прямі посилання на маршрути Vue.

## Міграції та реліз

Змініть SHA в `k8s/app/kustomization.yaml` і запустіть `bash k8s/up.sh`. Скрипт створює Job з тим самим образом API. Deployment оновлюється після завершення Job. Якщо Job падає, старі копії залишаються. Успішний Job зберігається одну годину, а після його прибирання повторний запуск того самого релізу повторно виконає ідемпотентний `alembic upgrade head`. Невдалий Job того самого SHA можна видалити після усунення причини, щоб повторити запуск. Міграції мають залишатися сумісними зі старими копіями під час rolling update.

`kubectl rollout undo` відкочує шаблон Deployment. Якщо потрібно зберегти попередній образ після наступного застосування Kustomize, поверніть попередній тег також у Git. Окремо перевірте сумісність попереднього образу з поточною схемою БД.

## Перевірки та докази

GitHub Actions перевіряє Kustomize через kubeconform і окремо підтверджує відхилення навмисно зіпсованого YAML, підіймає k3d та перевіряє API, SPA-маршрут і runtime-конфігурацію через Ingress. Для блокування злиття позначте `k8s-validation-and-smoke` обов'язковою перевіркою гілки `main`.

```bash
kubectl --context k3d-wishlist get nodes -o wide
kubectl --context k3d-wishlist -n wishlist get pods,svc,ingress
kubectl --context k3d-wishlist -n wishlist top pods --containers
bash k8s/verify.sh sha-d87999e
```

`verify.sh` призначений для окремого тестового кластера. Він перевіряє збереження рядка Postgres, друкує PV та його прив'язку до ноди, проводить реліз і відкат, видаляє один API-под, зупиняє Redis, вимикає агент на 6 хвилин і зменшує пам'ять API. Під час перевірок запити до `/wishlists` дозволяють побачити вплив відмов бази на читання даних. Вивід містить розподіл HTTP-кодів і кількість невдалих запитів. Ліміти та requests у маніфестах є стартовими значеннями. Після запуску звірте їх із `kubectl top`, запишіть показники й скоригуйте значення за потреби.

Перший [запуск CI](https://github.com/sarccasm/wishlist-api/actions/runs/47423138832) перевірив 12 валідних ресурсів, відхилив пошкоджений Deployment і виконав міграцію. Конвеєр зупинився на очікуванні Job. Виправлена перевірка враховує лише кінцеві умови Complete і Failed.
