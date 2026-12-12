# Sécurité de la base Supabase — constats et correctifs

Audit des fichiers `supabase/` (schema.sql + migrations v2 à v12) et du code
de l'app qui les utilise. Le correctif est dans
`migration_v13_securite.sql`. **Il n'est appliqué nulle part** : il faut
d'abord le tester sur une copie ou une branche de la base. L'ordre
d'application est décrit en tête du fichier.

## Constats (du plus grave au moins grave)

### Critique

1. **Auto-promotion via `profiles`** (`migration_v3_rls_fix.sql`, policy
   `profiles_own`). La policy `FOR ALL … WITH CHECK (id = auth.uid())` laisse
   chaque utilisateur modifier toute sa ligne : `role`, `shop_id`, `salary`,
   `is_active`. Comme les inscriptions sont publiques, n'importe qui peut créer
   un compte puis se déclarer `boss` d'une boutique dont il connaît l'UUID
   (visible dans les URL publiques des photos produits). Il peut aussi
   supprimer puis recréer sa ligne.
   L'app en dépend aujourd'hui : le boss crée un employé avec
   `supabase.auth.signUp` côté client (`services/auth.ts`), puis le profil du
   nouvel utilisateur reçoit son `shop_id` et son `role`
   (`app/(boss)/employes.tsx`, `app/(boss)/gestion.tsx`).

2. **`create_sale` ouverte à tous** (`migration_v12_sale_idempotency.sql`,
   avant `migration_v6_create_sale.sql`). Fonction `SECURITY DEFINER`, donc
   sans RLS, qui croit `p_shop_id` et `p_created_by` tels quels, avec
   `EXECUTE` accordé à `PUBLIC`. Avec la seule clé publique, on peut créer
   des ventes et faire baisser le stock de n'importe quelle boutique, au nom
   de n'importe qui.

### Élevé

3. **Vue `livraisons` sans RLS** (`migration_v4_driver.sql`). Créée sans
   `security_invoker`, elle s'exécute avec les droits de son propriétaire :
   toutes les livraisons de toutes les boutiques sont lisibles (fournisseurs,
   chauffeurs, téléphones, montants).

4. **Pas de règles par rôle** (non corrigé, voir plus bas). Toutes les
   policies sont `FOR ALL` sur la boutique : un compte `terrain` ou
   `diaspora` peut modifier ou supprimer les produits, clients, ventes et
   fournisseurs. Il peut aussi supprimer la boutique elle-même, ce qui
   supprime tout en cascade. La « lecture seule diaspora » n'est pas
   appliquée par la base.

### Moyen

5. **Storage trop ouvert.**
   - `product-images` (`migration_v9_product_images_storage.sql`) : tout
     utilisateur connecté peut remplacer ou supprimer les photos de **toutes**
     les boutiques.
   - `avatars` (`migration_v2.sql`) : tout utilisateur connecté peut déposer
     un fichier n'importe où dans le bucket (public).

6. **Inscriptions publiques actives.** N'importe qui peut créer un compte, ce
   qui rend le point 1 exploitable. À désactiver une fois la création
   d'employés passée côté serveur.

7. **`is_active` n'est appliqué nulle part.** Un employé « désactivé » garde
   tous ses accès. La colonne n'est utilisée ni dans les policies ni dans
   l'app.

### Faible / à décider

8. **`position_consent` vaut `true` par défaut**
   (`migration_v11_geolocation.sql`). Les clientes sont considérées comme
   d'accord pour être localisées et prévenues tant que personne ne décoche.
   Pour la vie privée, ce choix revient au propriétaire. La position GPS est
   une donnée sensible, et `false` par défaut serait plus prudent.

9. **Mot de passe d'exemple dans `scripts/beta-testers.sql`.** Le script
   contient un mot de passe d'exemple en clair. Il faut vérifier qu'aucun
   compte réel ne l'utilise.

10. **La base réelle diffère du repo.** Plusieurs objets ont été créés dans
    le dashboard et ne figurent pas dans le repo : le bucket `product-images`
    et ses policies INSERT/SELECT, et la première version de `create_sale`.
    Le repo ne contient non plus aucune policy qui laisse un boss lire ou
    modifier les profils de ses employés, alors que l'app le fait. Il faut
    comparer avec `pg_policies` avant d'appliquer.

## Ce que fait `migration_v13_securite.sql`

**ÉTAPE 1** (active, en une transaction) :

- **`create_sale`** : même signature, même corps, plus ces règles :
  - la vente est refusée si `p_shop_id` n'est pas la boutique de l'appelant ;
  - `created_by` = `auth.uid()` (`p_created_by` est ignoré mais gardé) ;
  - l'idempotence par `client_key` est limitée à la boutique ;
  - un produit d'une autre boutique fait échouer la vente ;
  - `EXECUTE` est retiré à `PUBLIC` et `anon`, et accordé à `authenticated`.
- **`livraisons`** : `security_invoker = true`, et plus de droits pour `anon`.
- **Storage** :
  - `product-images` : écriture limitée au dossier `<shop_id>/`, qui
    correspond au chemin réel de l'app. Des policies `RESTRICTIVE` bornent
    aussi les policies créées dans le dashboard.
  - `avatars` : dépôt limité à son propre dossier `<auth.uid()>/`. Un boss
    peut aussi déposer dans le dossier d'un employé de sa boutique, et dans
    `new/`, toléré temporairement : c'est un bug de l'app, dossier partagé
    entre tous les boss.
- **Profils** :
  - `profiles_own` est remplacée par deux policies : `SELECT` et `UPDATE` de
    sa propre ligne. Les clients ne peuvent plus faire d'`INSERT` ni de
    `DELETE` ; les lignes sont créées par le trigger `handle_new_user`.
  - Un trigger refuse tout changement de `role`, `shop_id`, `salary`,
    `is_active` (et `id`), sauf par un boss de la boutique de la ligne. Les
    appels service_role, l'éditeur SQL et `handle_new_user` ne sont pas
    concernés.
  - **Exception transitoire**, pour ne pas casser la création d'employés
    actuelle. Un compte `terrain` sans boutique, créé il y a moins de
    10 minutes, peut s'attribuer une seule fois une boutique en restant
    `terrain`.
  - Il est désormais impossible de se faire boss. Un employé retiré ne peut
    plus se rattacher seul.
  - **Risque restant** : un inconnu qui connaît l'UUID d'une boutique peut
    s'y rattacher comme `terrain` pendant ces 10 minutes.

**ÉTAPE 2** (commentée, à activer après l'Edge Function de création
d'employés) :

- ferme la fenêtre de 10 minutes ;
- en option (à décider, et à vérifier d'abord dans la vraie base), ajoute les
  policies qui laissent un boss lire et modifier les profils de sa boutique.

## Ce qui n'est PAS corrigé

- **Règles d'écriture par rôle et par commande** (terrain, diaspora). C'est au
  propriétaire de décider qui peut faire quoi. Par exemple : la diaspora en
  lecture seule ; le terrain sans droit de supprimer des ventes ni de
  modifier la boutique ; seul le boss supprime des produits ou des clients.
  Ensuite il faudra découper les policies `FOR ALL` en
  `SELECT/INSERT/UPDATE/DELETE`.
- **Désactiver les inscriptions publiques** dans Supabase Auth. Seulement
  après avoir passé la création d'employés dans une Edge Function, sinon
  `signUp` côté client ne fonctionne plus.
- **Edge Function de création d'employés** : elle reste à écrire.
  `auth.admin.createUser` avec la clé service_role, après avoir vérifié que
  l'appelant est boss. Il faudra aussi changer l'app pour l'appeler.
- **`position_consent` par défaut à `true`** : choix de vie privée du
  propriétaire.
- **`is_active`** : la colonne n'est toujours pas appliquée (policies ou
  app).
- **Photo d'un nouvel employé** envoyée dans `avatars/new/` : il faut corriger
  l'app pour envoyer la photo après la création du compte.

## Effets à surveiller dans l'app après l'ÉTAPE 1

- **File hors-ligne** : une vente rejouée par un autre utilisateur que son
  auteur est attribuée à l'utilisateur connecté. Si cet utilisateur est d'une
  autre boutique, la vente est refusée.
- **Création d'employé** : elle ne fonctionne que si la confirmation d'email
  est désactivée (la session bascule sur le nouveau compte, comme
  aujourd'hui) et si le profil est mis à jour dans les 10 minutes.
- **Liste et édition des employés par le boss** : sans policy « boss » sur
  `profiles` (voir l'ÉTAPE 2 optionnelle), le boss ne voit que son propre
  profil. C'est déjà le cas avec le repo actuel.
