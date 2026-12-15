import { createElement } from 'lwc';
import CsHomeLauncher from 'c/csHomeLauncher';

describe('c-cs-home-launcher', () => {
    afterEach(() => {
        while (document.body.firstChild) document.body.removeChild(document.body.firstChild);
    });

    it('shows the CV parser under the search box only when asked', async () => {
        const el = createElement('c-cs-home-launcher', { is: CsHomeLauncher });
        document.body.appendChild(el);
        await Promise.resolve();
        expect(el.shadowRoot.querySelector('.launcher')).not.toBeNull();
        expect(el.shadowRoot.querySelector('c-tx-resume-parser')).toBeNull();

        el.showCvParser = true;
        await Promise.resolve();
        expect(el.shadowRoot.querySelector('.l-parser c-tx-resume-parser')).not.toBeNull();
    });
});
