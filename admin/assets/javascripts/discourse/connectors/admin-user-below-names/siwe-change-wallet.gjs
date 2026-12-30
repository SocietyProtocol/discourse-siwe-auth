import Component from "@glimmer/component";
import { tracked } from "@glimmer/tracking";
import { on } from "@ember/modifier";
import { action } from "@ember/object";
import { service } from "@ember/service";
import ConfirmSession, {
  hasConfirmSessionMethod,
} from "discourse/components/dialog-messages/confirm-session";
import { ajax } from "discourse/lib/ajax";
import { popupAjaxError } from "discourse/lib/ajax-error";
import DButton from "discourse/ui-kit/d-button";
import { i18n } from "discourse-i18n";

// The question before the change. The addresses are compared by eye, so each has its own line.
const Question = <template>
  <p>{{i18n "admin.siwe_wallet.confirm" username=@model.username}}</p>
  <dl class="siwe-change-wallet-question">
    <dt>{{i18n "admin.siwe_wallet.old"}}</dt>
    <dd>{{@model.oldWallet}}</dd>
    <dt>{{i18n "admin.siwe_wallet.new"}}</dt>
    <dd>{{@model.newWallet}}</dd>
  </dl>
  <p>{{i18n "admin.siwe_wallet.consequences"}}</p>
  {{#if @model.emails.length}}
    <p>{{i18n "admin.siwe_wallet.email"}}
      {{#each @model.emails as |email|}}<br /><b>{{email}}</b>{{/each}}</p>
    <label class="checkbox-label">
      <input type="checkbox" {{on "change" @model.toggleRemoveEmail}} />
      {{i18n "admin.siwe_wallet.remove_email"}}
    </label>
  {{/if}}
  {{#if @model.secondFactor}}
    <p>{{i18n "admin.siwe_wallet.second_factor"}}</p>
  {{/if}}
</template>;

export default class SiweChangeWallet extends Component {
  static shouldRender(args, { currentUser }) {
    return currentUser?.admin && args.user.id > 0;
  }

  @service currentUser;
  @service dialog;
  @service toasts;

  @tracked wallet = this.args.user.siwe_wallet;
  @tracked newWallet = "";
  @tracked saving = false;
  removeEmail = false;

  get shownWallet() {
    return this.wallet || i18n("admin.siwe_wallet.none");
  }

  get cannotSave() {
    return this.saving || !this.newWallet.trim();
  }

  @action
  typed(event) {
    this.newWallet = event.target.value;
  }

  @action
  async save(event) {
    event.preventDefault();
    if (this.cannotSave) {
      return;
    }

    const user = this.args.user;
    try {
      const session = user.admin && (await this.currentUser.trustedSession());
      if (session && !session.success) {
        if (!hasConfirmSessionMethod(session.methods)) {
          return this.dialog.alert(
            i18n("user.confirm_access.external_login_required")
          );
        }
        return this.dialog.dialog({
          title: i18n("user.confirm_access.title"),
          type: "notice",
          bodyComponent: ConfirmSession,
          bodyComponentModel: { methods: session.methods },
          didConfirm: () => this.ask(),
        });
      }
    } catch (error) {
      return popupAjaxError(error);
    }
    this.ask();
  }

  async ask() {
    const user = this.args.user;
    try {
      await user.checkEmail();
    } catch (error) {
      return popupAjaxError(error);
    }
    this.removeEmail = false;
    this.dialog.confirm({
      title: i18n("admin.siwe_wallet.title"),
      bodyComponent: Question,
      bodyComponentModel: {
        username: user.username,
        oldWallet: this.shownWallet,
        newWallet: this.newWallet.trim(),
        emails: [user.email, ...(user.secondary_emails ?? [])].filter(
          (email) => email && !email.endsWith(".invalid")
        ),
        toggleRemoveEmail: (event) => (this.removeEmail = event.target.checked),
        secondFactor: user.second_factor_enabled,
      },
      confirmButtonLabel: "admin.siwe_wallet.button",
      confirmButtonClass: "btn-danger",
      didConfirm: () => this.change(),
    });
  }

  async change() {
    const user = this.args.user;
    this.saving = true;
    try {
      const { wallet } = await ajax(
        `/discourse-siwe/admin/users/${user.id}/wallet`,
        {
          type: "PUT",
          data: { wallet: this.newWallet, remove_email: this.removeEmail },
        }
      );
      this.wallet = wallet;
      this.newWallet = "";
      // The page shows a button to load these again.
      user.setProperties({
        email: undefined,
        secondary_emails: undefined,
        associated_accounts: undefined,
      });
      this.toasts.success({
        data: { message: i18n("admin.siwe_wallet.changed") },
      });
    } catch (error) {
      popupAjaxError(error);
    } finally {
      this.saving = false;
    }
  }

  <template>
    <div class="display-row siwe-change-wallet">
      <div class="field">{{i18n "admin.siwe_wallet.wallet"}}</div>
      <div class="value">{{this.shownWallet}}</div>
      <form class="controls" {{on "submit" this.save}}>
        <label for="siwe-new-wallet">{{i18n "admin.siwe_wallet.new"}}</label>
        <input
          id="siwe-new-wallet"
          type="text"
          placeholder="0x…"
          autocomplete="off"
          spellcheck="false"
          value={{this.newWallet}}
          {{on "input" this.typed}}
        />
        <DButton
          class="btn-default"
          @type="submit"
          @label="admin.siwe_wallet.button"
          @disabled={{this.cannotSave}}
        />
      </form>
    </div>
  </template>
}
