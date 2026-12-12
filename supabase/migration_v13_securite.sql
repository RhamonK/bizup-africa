-- =============================================================
-- Migration v13 — durcissement sécurité (RLS, RPC, Storage, profils)
-- =============================================================
--
-- ⚠️  NE PAS APPLIQUER DIRECTEMENT EN PRODUCTION.
--     1. Tester d'abord sur une copie / une branche de la base Supabase
--        (Branching, ou projet de test restauré depuis une sauvegarde).
--     2. Vérifier les parcours de l'app : vente en ligne + file hors-ligne,
--        upload photo produit, upload avatar, création / retrait d'employé.
--     3. Lancer les requêtes de contrôle en bas de fichier.
--     Prérequis : PostgreSQL 15+ (pour security_invoker sur les vues).
--
-- Ce que corrige chaque bloc (ÉTAPE 1, appliquée d'un bloc, en transaction) :
--
--   BLOC 0 — Fonctions utilitaires
--     my_role() et is_profile_in_my_shop(text), en SECURITY DEFINER pour
--     pouvoir être appelées depuis les policies et le trigger sans récursion RLS.
--
--   BLOC 1 — create_sale (CRITIQUE)
--     La fonction est SECURITY DEFINER (contourne la RLS) et faisait confiance
--     à p_shop_id et p_created_by, avec EXECUTE accordé à PUBLIC : n'importe qui
--     (même anonyme, avec la clé publique) pouvait créer des ventes et
--     décrémenter le stock de N'IMPORTE QUELLE boutique, au nom de n'importe qui.
--     → refus si p_shop_id <> my_shop_id() ; created_by = auth.uid() (le
--       paramètre p_created_by est gardé pour compatibilité mais ignoré) ;
--       la recherche d'idempotence par client_key est limitée à la boutique ;
--       un produit qui n'appartient pas à la boutique fait échouer la vente ;
--       EXECUTE retiré à PUBLIC et anon, accordé à authenticated.
--
--   BLOC 2 — Vue livraisons (ÉLEVÉ)
--     Créée sans security_invoker : elle s'exécute avec les droits de son
--     propriétaire et ignore la RLS → toutes les livraisons de toutes les
--     boutiques (fournisseurs, chauffeurs, téléphones, montants) lisibles.
--     → security_invoker = true (la RLS de stock_entries/products/suppliers
--       s'applique à nouveau) + plus aucun droit pour anon.
--
--   BLOC 3 — Storage (MOYEN)
--     product-images : UPDATE/DELETE autorisés à tout utilisateur connecté sur
--     tout le bucket (remplacer / supprimer les photos des autres boutiques).
--     avatars : INSERT autorisé n'importe où dans le bucket.
--     → product-images : écriture limitée au dossier <shop_id>/ de sa boutique
--       (l'app range les photos en `${shopId}/${productId}.${ext}`,
--       cf. services/storage.ts) ; des policies RESTRICTIVE couvrent aussi les
--       policies créées à la main dans le dashboard (absentes du repo).
--     → avatars : INSERT limité à son propre dossier <auth.uid()>/, ou, pour
--       un boss, au dossier d'un profil de sa boutique (gestion.tsx envoie la
--       photo d'un employé dans `${employeeId}/`) ; le dossier `new/` reste
--       toléré pour les boss (voir la note dans le bloc).
--
--   BLOC 4 — Profils (CRITIQUE)
--     La policy profiles_own (FOR ALL, WITH CHECK id = auth.uid()) laissait
--     chaque utilisateur modifier SA ligne en entier : role, shop_id, salary,
--     is_active. Comme les inscriptions sont publiques, n'importe qui pouvait
--     créer un compte puis se déclarer « boss » de n'importe quelle boutique
--     (le shop_id apparaît dans les URL publiques des photos produits).
--     Elle permettait aussi DELETE puis INSERT de sa propre ligne.
--     → profiles_own remplacée par SELECT + UPDATE sur sa ligne uniquement
--       (le client n'insère ni ne supprime jamais de profil : la ligne est
--       créée par le trigger handle_new_user sur auth.users) ;
--     → trigger BEFORE INSERT OR UPDATE qui refuse, hors service_role / SQL
--       editor, toute modification de role, shop_id, salary, is_active (et id)
--       sauf par un boss de la boutique de la ligne visée.
--
--     POURQUOI UNE EXCEPTION TRANSITOIRE ?
--     Aujourd'hui un boss crée un employé côté client : supabase.auth.signUp()
--     (services/auth.ts), puis updateProfile(userId, { shop_id, role, ... })
--     (app/(boss)/employes.tsx et gestion.tsx). Quand la confirmation d'email
--     est désactivée, signUp bascule la session sur le NOUVEL utilisateur :
--     c'est donc l'employé lui-même qui écrit son shop_id. La base ne peut pas
--     distinguer ce cas d'un attaquant qui fait exactement la même chose.
--     Il est impossible de garder ce parcours ET d'être sûr sans changer la
--     création d'employés (Edge Function avec service_role, ou invitation).
--     L'ÉTAPE 1 garde donc une fenêtre étroite : un compte « terrain » sans
--     boutique, créé il y a moins de 10 minutes, peut s'attribuer UNE fois un
--     shop_id (et un salaire) en restant « terrain ». Il ne peut plus jamais
--     devenir boss, et un employé retiré ne peut plus se rattacher seul.
--     Risque résiduel : un inconnu qui connaît l'UUID d'une boutique peut s'y
--     rattacher comme « terrain » dans les 10 minutes suivant son inscription.
--     L'ÉTAPE 2 (en bas, commentée) ferme cette fenêtre.
--
-- ORDRE D'APPLICATION
--   1. Copie / branche de test : appliquer ce fichier tel quel (ÉTAPE 1),
--      tester, lancer les requêtes de contrôle.
--   2. Production : appliquer ce fichier tel quel (ÉTAPE 1).
--   3. Créer l'Edge Function de création d'employés (auth.admin.createUser +
--      écriture du profil avec la clé service_role, après vérification que
--      l'appelant est boss de la boutique) et faire pointer l'app dessus.
--   4. Désactiver les inscriptions publiques (Supabase > Auth > Sign In /
--      Providers > « Allow new users to sign up ») : à faire APRÈS l'étape 3,
--      sinon la création d'employés côté client ne marche plus.
--   5. Décommenter et appliquer l'ÉTAPE 2 en bas du fichier.
--
-- Points à vérifier dans la vraie base (créés via le dashboard, absents du
-- repo) : la création du bucket product-images et ses policies INSERT/SELECT,
-- et d'éventuelles policies supplémentaires sur profiles (le repo ne contient
-- aucune policy qui laisse un boss lire ou modifier ses employés).
-- =============================================================

BEGIN;

-- ─────────────────────────────────────────────────────────────
-- BLOC 0 — Fonctions utilitaires
-- ─────────────────────────────────────────────────────────────

-- Rôle de l'utilisateur courant. SECURITY DEFINER : lit profiles sans passer
-- par la RLS, donc utilisable dans une policy de profiles sans récursion.
CREATE OR REPLACE FUNCTION public.my_role()
RETURNS text
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT role FROM public.profiles WHERE id = auth.uid();
$$;

-- Vrai si le profil d'identifiant p_profile_id (texte : vient d'un nom de
-- dossier Storage) appartient à la même boutique que l'utilisateur courant.
CREATE OR REPLACE FUNCTION public.is_profile_in_my_shop(p_profile_id text)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.profiles target
    JOIN public.profiles me ON me.id = auth.uid()
    WHERE target.id::text = p_profile_id
      AND me.shop_id IS NOT NULL
      AND target.shop_id = me.shop_id
  );
$$;

REVOKE EXECUTE ON FUNCTION public.my_role() FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.is_profile_in_my_shop(text) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION public.my_role() TO authenticated, service_role;
GRANT  EXECUTE ON FUNCTION public.is_profile_in_my_shop(text) TO authenticated, service_role;

-- ─────────────────────────────────────────────────────────────
-- BLOC 1 — create_sale : vérifier la boutique et l'auteur
-- ─────────────────────────────────────────────────────────────
-- Même signature (9 arguments) et même corps que migration_v12, avec :
--   • refus si p_shop_id n'est pas la boutique de l'appelant ;
--   • created_by = auth.uid() (p_created_by ignoré, gardé pour compatibilité :
--     services/sales.ts et lib/offlineQueue.ts l'envoient toujours) ;
--   • recherche d'idempotence limitée à la boutique de l'appelant ;
--   • chaque produit doit appartenir à la boutique.
CREATE OR REPLACE FUNCTION public.create_sale(
  p_shop_id uuid,
  p_created_by uuid,
  p_total_amount numeric,
  p_paid_amount numeric,
  p_credit_amount numeric,
  p_date date,
  p_pay_mode text,
  p_items jsonb,
  p_client_key uuid DEFAULT NULL
)
RETURNS SETOF sales
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_sale    sales;
  v_item    jsonb;
  v_my_shop uuid := public.my_shop_id();
BEGIN
  -- Garde-fou : seul un membre authentifié de la boutique peut y vendre.
  IF auth.uid() IS NULL OR v_my_shop IS NULL OR p_shop_id IS DISTINCT FROM v_my_shop THEN
    RAISE EXCEPTION 'create_sale : boutique non autorisée'
      USING ERRCODE = '42501';
  END IF;

  -- p_created_by n'est plus utilisé : l'auteur est toujours l'appelant.
  INSERT INTO sales (shop_id, created_by, total_amount, paid_amount, credit_amount, date, pay_mode, client_key)
  VALUES (p_shop_id, auth.uid(), p_total_amount, p_paid_amount, p_credit_amount, p_date, p_pay_mode, p_client_key)
  ON CONFLICT (client_key) WHERE client_key IS NOT NULL DO NOTHING
  RETURNING * INTO v_sale;

  -- Clé déjà enregistrée : on renvoie la vente existante, sans toucher au stock.
  -- Limité à la boutique de l'appelant : une clé appartenant à une autre
  -- boutique ne renvoie rien (et ne crée rien).
  IF v_sale.id IS NULL THEN
    IF p_client_key IS NOT NULL THEN
      SELECT * INTO v_sale
      FROM sales
      WHERE client_key = p_client_key
        AND shop_id = p_shop_id;
      IF v_sale.id IS NOT NULL THEN
        RETURN NEXT v_sale;
      END IF;
    END IF;
    RETURN;
  END IF;

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_items)
  LOOP
    -- Le produit doit appartenir à la boutique (sinon toute la vente est annulée).
    IF NOT EXISTS (
      SELECT 1 FROM products
      WHERE id = (v_item->>'product_id')::uuid
        AND shop_id = p_shop_id
    ) THEN
      RAISE EXCEPTION 'create_sale : produit % hors de la boutique', v_item->>'product_id'
        USING ERRCODE = '42501';
    END IF;

    INSERT INTO sale_items (sale_id, product_id, quantity, unit_price, total)
    VALUES (
      v_sale.id,
      (v_item->>'product_id')::uuid,
      (v_item->>'quantity')::numeric,
      (v_item->>'unit_price')::numeric,
      (v_item->>'total')::numeric
    );

    UPDATE products
    SET stock_quantity = GREATEST(0, stock_quantity - (v_item->>'quantity')::numeric)
    WHERE id = (v_item->>'product_id')::uuid
      AND shop_id = p_shop_id;
  END LOOP;

  RETURN NEXT v_sale;
END;
$function$;

REVOKE EXECUTE ON FUNCTION public.create_sale(uuid, uuid, numeric, numeric, numeric, date, text, jsonb, uuid) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION public.create_sale(uuid, uuid, numeric, numeric, numeric, date, text, jsonb, uuid) TO authenticated, service_role;

-- ─────────────────────────────────────────────────────────────
-- BLOC 2 — Vue livraisons : appliquer la RLS de l'appelant
-- ─────────────────────────────────────────────────────────────
ALTER VIEW public.livraisons SET (security_invoker = true);
REVOKE ALL ON public.livraisons FROM anon;

-- ─────────────────────────────────────────────────────────────
-- BLOC 3 — Storage
-- ─────────────────────────────────────────────────────────────

-- 3a. product-images — chemins de l'app : `${shopId}/${productId}.${ext}`
--     (services/storage.ts, uploadProductImage). Le 1er dossier = shop_id.
DROP POLICY IF EXISTS "product_images_update" ON storage.objects;
CREATE POLICY "product_images_update" ON storage.objects
  FOR UPDATE TO authenticated
  USING      (bucket_id = 'product-images' AND (storage.foldername(name))[1] = public.my_shop_id()::text)
  WITH CHECK (bucket_id = 'product-images' AND (storage.foldername(name))[1] = public.my_shop_id()::text);

DROP POLICY IF EXISTS "product_images_delete" ON storage.objects;
CREATE POLICY "product_images_delete" ON storage.objects
  FOR DELETE TO authenticated
  USING (bucket_id = 'product-images' AND (storage.foldername(name))[1] = public.my_shop_id()::text);

-- Les policies INSERT/SELECT de product-images ont été créées dans le
-- dashboard (noms inconnus ici). Des policies RESTRICTIVE s'ajoutent en ET à
-- toutes les policies permissives : elles bornent l'écriture au dossier de la
-- boutique quelle que soit la policy d'origine. Elles n'ont aucun effet sur
-- les autres buckets (condition « bucket_id <> 'product-images' OR … »).
DROP POLICY IF EXISTS "product_images_guard_insert" ON storage.objects;
CREATE POLICY "product_images_guard_insert" ON storage.objects
  AS RESTRICTIVE FOR INSERT TO authenticated
  WITH CHECK (bucket_id <> 'product-images'
              OR (storage.foldername(name))[1] = public.my_shop_id()::text);

DROP POLICY IF EXISTS "product_images_guard_update" ON storage.objects;
CREATE POLICY "product_images_guard_update" ON storage.objects
  AS RESTRICTIVE FOR UPDATE TO authenticated
  USING      (bucket_id <> 'product-images'
              OR (storage.foldername(name))[1] = public.my_shop_id()::text)
  WITH CHECK (bucket_id <> 'product-images'
              OR (storage.foldername(name))[1] = public.my_shop_id()::text);

DROP POLICY IF EXISTS "product_images_guard_delete" ON storage.objects;
CREATE POLICY "product_images_guard_delete" ON storage.objects
  AS RESTRICTIVE FOR DELETE TO authenticated
  USING (bucket_id <> 'product-images'
         OR (storage.foldername(name))[1] = public.my_shop_id()::text);

-- 3b. avatars — chemins de l'app : `${userId}/avatar.${ext}` (uploadAvatar).
--     • profils (boss + terrain) : userId = l'utilisateur lui-même ;
--     • gestion.tsx (boss) : userId = l'employé édité, ou 'new' pendant la
--       création d'un employé (le compte n'existe pas encore).
--     NOTE : le dossier `new/` est partagé par TOUS les boss de toutes les
--     boutiques (bug applicatif : la 2e photo écrase/échoue). Il reste toléré
--     pour les boss afin de ne pas casser l'écran ; à corriger dans l'app en
--     envoyant la photo APRÈS la création du compte, puis retirer cette ligne.
DROP POLICY IF EXISTS "avatars_auth_upload" ON storage.objects;
CREATE POLICY "avatars_auth_upload" ON storage.objects
  FOR INSERT TO authenticated
  WITH CHECK (
    bucket_id = 'avatars'
    AND (
      (storage.foldername(name))[1] = auth.uid()::text
      OR (public.my_role() = 'boss'
          AND public.is_profile_in_my_shop((storage.foldername(name))[1]))
      OR (public.my_role() = 'boss'
          AND (storage.foldername(name))[1] = 'new')   -- toléré temporairement
    )
  );

-- Même règle en RESTRICTIVE, au cas où une autre policy INSERT plus large
-- existerait sur avatars dans le dashboard.
DROP POLICY IF EXISTS "avatars_guard_insert" ON storage.objects;
CREATE POLICY "avatars_guard_insert" ON storage.objects
  AS RESTRICTIVE FOR INSERT TO authenticated
  WITH CHECK (
    bucket_id <> 'avatars'
    OR (storage.foldername(name))[1] = auth.uid()::text
    OR (public.my_role() = 'boss'
        AND public.is_profile_in_my_shop((storage.foldername(name))[1]))
    OR (public.my_role() = 'boss'
        AND (storage.foldername(name))[1] = 'new')     -- toléré temporairement
  );

-- (Les policies avatars UPDATE/DELETE de migration_v2 limitent déjà au
--  dossier <auth.uid()>/ : inchangées.)

-- ─────────────────────────────────────────────────────────────
-- BLOC 4 — Profils : plus d'auto-promotion
-- ─────────────────────────────────────────────────────────────

-- 4a. Remplacer FOR ALL par SELECT + UPDATE sur sa propre ligne.
--     Plus d'INSERT ni de DELETE côté client (le trigger handle_new_user crée
--     la ligne ; l'app ne fait que select/update sur profiles).
DROP POLICY IF EXISTS "profiles_own" ON public.profiles;
DROP POLICY IF EXISTS "profiles_select_own" ON public.profiles;
DROP POLICY IF EXISTS "profiles_update_own" ON public.profiles;

CREATE POLICY "profiles_select_own" ON public.profiles
  FOR SELECT TO authenticated
  USING (id = auth.uid());

CREATE POLICY "profiles_update_own" ON public.profiles
  FOR UPDATE TO authenticated
  USING (id = auth.uid())
  WITH CHECK (id = auth.uid());

-- 4b. Interrupteur de la fenêtre d'auto-rattachement (voir l'en-tête).
--     ÉTAPE 1 : true. ÉTAPE 2 : remplacé par false.
CREATE OR REPLACE FUNCTION public.profiles_self_onboarding_open()
RETURNS boolean
LANGUAGE sql
STABLE
AS $$ SELECT true; $$;

-- 4c. Trigger de garde sur les colonnes sensibles.
CREATE OR REPLACE FUNCTION public.profiles_guard_sensitive_columns()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE
  v_my_role text;
  v_my_shop uuid;
BEGIN
  -- Appels de confiance : service_role (Edge Functions), SQL editor (postgres),
  -- fonctions SECURITY DEFINER comme handle_new_user. Seuls les rôles exposés
  -- via l'API (authenticated, anon) sont contrôlés.
  IF current_user NOT IN ('authenticated', 'anon') THEN
    RETURN NEW;
  END IF;

  IF TG_OP = 'INSERT' THEN
    -- Aucune policy n'autorise plus l'INSERT client ; défense en profondeur
    -- si une policy du dashboard le permettait : valeurs neutres forcées.
    NEW.role      := 'terrain';
    NEW.shop_id   := NULL;
    NEW.salary    := NULL;
    NEW.is_active := true;
    RETURN NEW;
  END IF;

  -- UPDATE : l'identifiant ne change jamais côté client.
  IF NEW.id IS DISTINCT FROM OLD.id THEN
    RAISE EXCEPTION 'profiles : modification de id interdite' USING ERRCODE = '42501';
  END IF;

  -- Rien de sensible ne change : OK (nom, téléphone, photo, poste, date…).
  IF  NEW.role      IS NOT DISTINCT FROM OLD.role
  AND NEW.shop_id   IS NOT DISTINCT FROM OLD.shop_id
  AND NEW.salary    IS NOT DISTINCT FROM OLD.salary
  AND NEW.is_active IS NOT DISTINCT FROM OLD.is_active THEN
    RETURN NEW;
  END IF;

  v_my_role := public.my_role();
  v_my_shop := public.my_shop_id();

  -- Cas normal : un boss gère une ligne de SA boutique, et ne peut la
  -- déplacer que vers sa boutique ou hors boutique (retrait d'accès).
  IF v_my_role = 'boss'
     AND v_my_shop IS NOT NULL
     AND OLD.shop_id = v_my_shop
     AND (NEW.shop_id IS NULL OR NEW.shop_id = v_my_shop) THEN
    RETURN NEW;
  END IF;

  -- Exception TRANSITOIRE (ÉTAPE 1) : parcours actuel de création d'employé
  -- côté client. Un compte terrain tout neuf, sans boutique, peut s'attribuer
  -- une boutique (et un salaire initial) en restant terrain et actif.
  IF public.profiles_self_onboarding_open()
     AND OLD.id = auth.uid()
     AND OLD.shop_id IS NULL
     AND NEW.shop_id IS NOT NULL
     AND OLD.role = 'terrain'
     AND NEW.role = 'terrain'
     AND NEW.is_active IS NOT DISTINCT FROM OLD.is_active
     AND (NEW.salary IS NOT DISTINCT FROM OLD.salary OR OLD.salary IS NULL)
     AND OLD.created_at > now() - interval '10 minutes' THEN
    RETURN NEW;
  END IF;

  RAISE EXCEPTION 'profiles : seul un boss de la boutique peut modifier role, shop_id, salary ou is_active'
    USING ERRCODE = '42501';
END;
$$;

DROP TRIGGER IF EXISTS profiles_guard_sensitive_columns ON public.profiles;
CREATE TRIGGER profiles_guard_sensitive_columns
  BEFORE INSERT OR UPDATE ON public.profiles
  FOR EACH ROW EXECUTE FUNCTION public.profiles_guard_sensitive_columns();

COMMIT;


-- =============================================================
-- ÉTAPE 2 (à activer après la fonction de création d'employés)
-- =============================================================
-- À décommenter et appliquer UNIQUEMENT quand :
--   • l'Edge Function de création d'employés existe (elle crée le compte avec
--     auth.admin.createUser et écrit shop_id/role/salary avec la clé
--     service_role, après avoir vérifié que l'appelant est boss) ;
--   • l'app appelle cette fonction au lieu de supabase.auth.signUp ;
--   • les inscriptions publiques sont désactivées dans Supabase Auth.
-- Effet : ferme la fenêtre d'auto-rattachement de 10 minutes. Plus aucun
-- utilisateur ne peut modifier son propre shop_id / role / salary / is_active.
--
-- BEGIN;
--
-- CREATE OR REPLACE FUNCTION public.profiles_self_onboarding_open()
-- RETURNS boolean
-- LANGUAGE sql
-- STABLE
-- AS $$ SELECT false; $$;
--
-- -- OPTIONNEL — à décider par le propriétaire, et à vérifier d'abord dans la
-- -- vraie base (une policy équivalente existe peut-être déjà via le dashboard) :
-- -- le repo ne contient AUCUNE policy qui laisse un boss lire ou modifier les
-- -- profils de ses employés, alors que l'app le fait (liste des employés,
-- -- édition du salaire, retrait d'accès). Sans elle, ces écrans ne voient que
-- -- le profil du boss. Le trigger ci-dessus borne ce qu'un boss peut changer.
-- -- CREATE POLICY "profiles_boss_select_shop" ON public.profiles
-- --   FOR SELECT TO authenticated
-- --   USING (public.my_role() = 'boss' AND public.is_profile_in_my_shop(id::text));
-- -- CREATE POLICY "profiles_boss_update_shop" ON public.profiles
-- --   FOR UPDATE TO authenticated
-- --   USING (public.my_role() = 'boss' AND public.is_profile_in_my_shop(id::text))
-- --   WITH CHECK (shop_id IS NULL OR shop_id = public.my_shop_id());
--
-- COMMIT;


-- =============================================================
-- REQUÊTES DE CONTRÔLE (à lancer sur la copie de test après l'ÉTAPE 1)
-- =============================================================
-- -- create_sale n'est plus exécutable par anon :
-- SELECT has_function_privilege('anon',
--   'public.create_sale(uuid, uuid, numeric, numeric, numeric, date, text, jsonb, uuid)', 'EXECUTE');  -- attendu : false
--
-- -- La vue livraisons respecte la RLS :
-- SELECT relname, reloptions FROM pg_class WHERE relname = 'livraisons';  -- attendu : {security_invoker=true}
--
-- -- Policies actives sur profiles et storage.objects :
-- SELECT schemaname, tablename, policyname, permissive, roles, cmd
-- FROM pg_policies
-- WHERE (schemaname = 'public' AND tablename = 'profiles')
--    OR (schemaname = 'storage' AND tablename = 'objects')
-- ORDER BY tablename, policyname;
--
-- -- Tests manuels depuis l'app (compte terrain de test) :
-- --   • update profiles set role = 'boss' → doit échouer (42501) ;
-- --   • rpc create_sale avec le shop_id d'une autre boutique → doit échouer ;
-- --   • upload d'une photo produit dans le dossier d'une autre boutique → refusé.
