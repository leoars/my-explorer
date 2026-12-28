# My Explorer

[English](README.md) · [Português (Brasil)](README.pt-BR.md) · [Español](README.es.md) · [Français](README.fr.md) · [Deutsch](README.de.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Italiano](README.it.md)

**Suíte My:** **My Explorer** · [My Notepad](https://github.com/leoars/My-Notepad) · [My Paint](https://github.com/leoars/my-paint) · [My Calc](https://github.com/leoars/my-calc)

My Explorer é um gerenciador de arquivos nativo para macOS. Ele reúne árvore de pastas, abas, barra de comandos e várias visualizações com a Lixeira, os volumes, o iCloud e os aplicativos do Mac.

![Pasta de fotos em Ícones grandes, com miniaturas e o painel de visualização aberto, ainda sem foto selecionada](docs/screenshots/navigation-pt-BR.png)

## Instalar

Abra o DMG, copie **My Explorer** para **Aplicativos**, ejete a imagem de disco e abra o aplicativo. As versões publicadas são assinadas com Developer ID e notarizadas pela Apple. [Baixar para Mac](https://github.com/leoars/my-explorer/releases/latest)

Requer macOS 14 ou posterior, em Apple Silicon ou Intel. Se você está atualizando de uma versão anterior, o macOS pode pedir de novo as permissões de privacidade e o acesso às senhas que o aplicativo guardou nas Chaves.

Para instalar o My Explorer, o My Notepad, o My Paint e o My Calc de uma vez, use o [instalador da suíte My](https://github.com/leoars/my-suite).

## Funcionalidades

### Navegação

- Árvore de pastas com Pasta pessoal, Área de Trabalho, Documentos, Downloads, Imagens, Música, Vídeos, Este Mac, Volumes, Armazenamento em nuvem, Buscas salvas, iPhone e iPad e Lixeira.
- O **iCloud Drive** e a pasta local do **Dropbox** têm linhas próprias na árvore quando existem neste Mac. São as pastas que o macOS e o app do Dropbox mantêm no Mac; o My Explorer não se conecta a nenhum dos dois serviços.
- **Favoritas** e **Recentes** ocupam uma linha cada na árvore e abrem as pastas na lista. A lista pode ser ordenada por coluna ou ficar na ordem do grupo, e as favoritas são postas em ordem arrastando na lista. Pastas da nuvem também podem ser favoritas.
- Seção **Etiquetas** na árvore, com as cores do sistema e as etiquetas já vistas: um clique procura no Mac os itens daquela etiqueta.
- Abas, cada uma com histórico, seleção, ordenação e filtro próprios. O botão de nova aba fica logo depois da última.
- Várias janelas: **Arquivo › Nova janela** (⌘N) ou o menu do ícone no Dock abre outra janela na pasta da janela da frente, com abas próprias.
- Uma barra de endereço só: mostra a trilha de pastas clicável e vira o caminho em texto quando você clica nela, com sugestões enquanto digita. O caminho de um arquivo, como `~/Documents/notas.txt`, abre a pasta dele com o arquivo selecionado.
- **Voltar**, **Avançar**, **Subir** e **Atualizar**. A lista se atualiza sozinha quando os arquivos mudam por fora.
- **Filtrar esta pasta** pelo nome, e **Pesquisar arquivos…** por nome, extensão, conteúdo, data e etiquetas, nesta pasta ou no Mac inteiro. As buscas podem ser salvas na árvore.
- Menus dentro da janela (My Explorer, Arquivo, Editar, Exibir, Navegar, Janela, Ajuda), além da barra de menus do macOS.
- Pastas e arquivos arrastados para o ícone no Dock abrem numa aba. Em Opções › Geral, o “Mostrar no Finder” dos outros aplicativos pode abrir no My Explorer.

### Visualizações e classificação

- Cinco modos, lembrados por pasta: **Detalhes**, **Lista**, **Ícones pequenos**, **Ícones grandes** e **Galeria**.
- Em Ícones grandes e na Galeria, fotos e vídeos aparecem com miniatura.
- **Classificar** por nome, data de modificação, tipo ou tamanho, em ordem crescente ou decrescente.
- Em Detalhes, arraste os cabeçalhos para mudar a ordem ou a largura das colunas.
- **Agrupar por** nome, tipo, data de modificação, tamanho ou etiqueta, em Detalhes e nos ícones, com grupos de datas (Hoje, Ontem, Mais cedo nesta semana…). Os grupos recolhem com um clique, e a escolha fica guardada por pasta.
- As cores das etiquetas do Finder aparecem ao lado do nome na lista e embaixo dos ícones.
- **Visualização Rápida** na barra de espaço, como no Finder.
- **Itens ocultos** e **Extensões de nomes de arquivo** no menu Exibir.

![Pasta de documentos em Detalhes, com as colunas Nome, Data de modificação, Tipo e Tamanho](docs/screenshots/details-pt-BR.png)

### Operações com arquivos

- Barra de comandos com **Novo**, **Recortar**, **Copiar**, **Colar**, **Renomear**, **Compartilhar** e **Excluir**.
- **Novo** › Pasta, Arquivo de texto, Imagem PNG, Imagem JPEG ou Arquivo Markdown cria o item direto na lista, com o nome pronto para editar: Enter mantém o nome e Esc cancela o item. Numa nuvem ou num servidor, **Novo** › tem só Pasta.
- O mesmo **Novo** › está no menu de um lugar vazio da lista e, na árvore, no menu de uma pasta, de um volume ou de uma conexão de nuvem, onde cria o item dentro da pasta clicada. A lista sempre deixa um espaço vazio depois do último item, para que uma pasta cheia ainda tenha onde clicar.
- Itens recortados ficam esmaecidos até serem colados.
- Copiar e mover com progresso, pausa e verificação. Se o nome já existir: substituir, mesclar pastas, manter ambos ou ignorar.
- Cópias, movimentações e exclusões rodam ao mesmo tempo: uma linha para cada uma na janela de progresso, com **Pausar** e **Cancelar** próprios. Uma operação sobre itens que outra está usando espera a vez e começa sozinha.
- **Desfazer** para até 20 cópias, movimentações e exclusões da sessão.
- Renomear no próprio lugar com F2 ou com um segundo clique lento no nome. Com vários itens selecionados, renomear todos de uma vez, como no Finder: substituir texto, acrescentar texto ou numerar, com prévia.
- **Duplicar** e **Criar atalho**, que cria um atalho do Finder ao lado do item.
- Ao arrastar, parar sobre uma pasta abre a pasta, e parar sobre outra aba passa para ela.
- Lixeira na árvore, onde você pode soltar arquivos da lista, com **Restaurar**, **Excluir definitivamente…** e **Esvaziar Lixeira…**.
- Depois de excluir, o item seguinte fica selecionado: basta apertar Del de novo para excluí-lo também. Dá para desligar em Opções.
- Quando falta permissão para mover uma pasta para a Lixeira, o macOS pede a senha de administrador, como no Finder. Quando quem recusa é a privacidade do macOS (por exemplo, no iCloud Drive sem o Acesso Total ao Disco), o app explica e abre o ajuste.
- **Compactar para ZIP** e **Extrair ZIP**. O ZIP leva o nome do arquivo sem a extensão, e arquivos de mesmo nome vão para o mesmo ZIP.
- Um ZIP deste Mac abre como pasta, na árvore e na lista: copie, cole, mova, renomeie, crie pastas e exclua dentro dele, com **Desfazer**. Quando você altera um arquivo aberto de um ZIP, o app oferece atualizar o ZIP.
- Arrastar e soltar dentro do aplicativo, para outros aplicativos e a partir deles.
- **Propriedades** com caminho e permissões; em um volume, capacidade total, usada e livre. As Propriedades abrem em uma janela própria, que pode ser movida.
- **Propriedades** de vários itens: quantos são, o tipo e o tamanho total, contando o que há dentro das pastas.
- **Bloqueado** e **Comentários** em Propriedades, como no Finder. Um item bloqueado pede confirmação antes de ir para a Lixeira.
- **Abrir com**, com os aplicativos que abrem os arquivos selecionados, **Outro…** e a troca do aplicativo padrão para o tipo de arquivo.
- **Compartilhar…** (inclusive por AirDrop), **Editar etiquetas do Finder…** e **Copiar caminho**.
- Ações rápidas para imagens e PDFs: girar, converter em JPEG ou PNG e criar PDF.

### Macros

- **Gravar macro** grava as teclas que você aperta nas janelas do My Explorer; **Parar gravação** pede um nome. Cliques não são gravados.
- **Executar macro** repete a macro selecionada na janela da frente. A setinha ao lado lista as macros pelo nome, para escolher, renomear ou excluir.
- Em Opções, escolha se a macro guarda o intervalo entre as teclas ou as executa uma após a outra, o mais rápido que o app acompanha.
- Shift+1 a Shift+0 executam as macros 1 a 10 nos itens selecionados.

### Painel de visualização e visualizador de mídia

- O painel de visualização mostra imagens, vídeo e áudio com controles de reprodução, PDF com passagem de páginas e os demais tipos pelo Quick Look.
- Vídeos AVI (H.264, HEVC ou Motion JPEG, com som PCM, AAC ou MP3) tocam no painel de visualização e no visualizador, sem conversão demorada.
- Arquivos Markdown aparecem formatados no painel de visualização (títulos, listas e listas de tarefas, tabelas, código com realce de sintaxe, notas de rodapé, imagens da mesma pasta), com um botão para ver o texto original. Imagens remotas não são baixadas, e os links só abrem com um clique.
- Arquivos de código e de configuração aparecem coloridos no painel de visualização. JSON é reorganizado com recuo, com níveis que se recolhem e alternância para o texto como escrito; um arquivo HTML aparece como página, com scripts desligados e sem nenhum acesso à rede, e um link para a web só abre depois que você confirma o endereço.
- Arquivos CSV e TSV aparecem como tabela, com o cabeçalho fixo enquanto as linhas rolam e alternância para o texto.
- ZIP, TAR, 7z, RAR e outros arquivos compactados mostram a lista do que contêm, com tamanhos e datas, sem extrair nada. Patches, legendas, listas de propriedades e notebooks Jupyter aparecem como texto legível; nada de um notebook é executado.
- O visualizador abre imagens, vídeos e áudios em janela própria, avança pelos arquivos da pasta com as setas e dá zoom de 1% a 800%.
- Imagens animadas (WebP, GIF, APNG) são reproduzidas.
- A reprodução automática de vídeos pode ser desligada em Opções.

### Reconhecimento de texto (OCR)

- **Extrair texto…** de imagens e PDFs digitalizados, com detecção do idioma, para copiar ou salvar como TXT.
- **Criar PDF pesquisável…**, um arquivo por vez ou em lote de até 50.
- Tudo é feito no próprio Mac.

### iCloud

- Estado de cada item do iCloud Drive na lista: no Mac, somente on-line, baixando ou enviando.
- Baixar um arquivo com um clique, com o progresso no ícone, e **Remover download deste Mac**.
- Baixar tudo de uma pasta ou só a seleção, com confirmação para muitos arquivos e uma reserva de espaço em disco que nunca é ultrapassada.

### Armazenamento em nuvem

- Amazon S3: conectar um bucket, navegar, copiar entre o Mac e a nuvem, mover, criar pastas e excluir. As credenciais ficam nas Chaves do macOS.
- Azure Blob Storage e Google Cloud Storage são experimentais.
- Servidores SFTP, com entrada por senha ou por chave Ed25519 ou ECDSA sem senha e a chave do servidor conferida na primeira conexão: navegar, abrir, copiar e colar ou arrastar entre o Mac e o servidor, criar pastas, renomear e excluir. No servidor, a exclusão é definitiva.
- Arquivos e pastas de uma nuvem ou de um servidor podem ser arrastados para o Finder e para outros aplicativos: o item é baixado onde for solto.

### Pastas protegidas

- **Proteger pasta…** guarda uma pasta em um cofre cifrado com AES-256, aberto por senha. Depois de aberta, ela é uma pasta comum no próprio lugar, para o My Explorer e para os outros aplicativos.
- Bloqueio automático ao bloquear a sessão, ao dormir e ao sair, e, se você quiser, depois de um tempo sem uso (Opções › Geral). Um botão na barra de status bloqueia a pasta em que você está.
- **Abrir com Touch ID**, opcional para cada pasta.
- Se outro aplicativo estiver com um arquivo da pasta aberto, o My Explorer avisa antes de bloquear.
- Uma senha mestra opcional abre todas as pastas. Quem a esquecer pode criar outra e religar as pastas a ela com a senha de cada uma.

### Git

- Marcas de estado nos arquivos de um repositório local e a branch na barra de status.
- **Ver alterações** e **Ver histórico**, preparar e retirar arquivos, commit, trocar de branch, fetch, pull e push, usando o Git instalado no Mac. As ações rodam no Terminal ou, se você preferir, dentro do próprio My Explorer (Opções › Integrações).

### Volumes e rede

- Ejetar discos, **Conectar ao servidor…** por SMB, NFS, WebDAV ou FTP (este, só para leitura) e importar fotos de um iPhone ou iPad.
- O grupo **Rede** da árvore encontra os servidores de arquivos da rede local, e um clique conecta.

### Opções e aparência

- Restaurar as abas ou a última pasta ao abrir, confirmar exclusões, expandir a árvore até a pasta aberta e idioma da interface.
- Na primeira abertura de cada dia, o app confere se ainda tem o Acesso Total ao Disco, que a exclusão no iCloud Drive exige, e explica como ativá-lo de novo.
- Tamanhos de fonte separados para a árvore, a lista, os menus e as barras. Tema claro ou escuro, seguindo o sistema.
- Atualizações: o aplicativo pode verificar novas versões ao abrir e instalar a que você aceitar.
- Disponível em português, inglês, espanhol, francês, alemão, japonês, coreano e italiano, com troca imediata.

### Automação

- Uma linha de comando e um servidor MCP permitem que um assistente de IA trabalhe em pastas que você autorizar, por 24 horas. Experimental e desligado por padrão: **Opções → Integrações → Conectar um assistente de IA**.

## Atalhos

Os atalhos com Ctrl funcionam como você já conhece, inclusive nos campos de texto; os equivalentes com ⌘ também.

| Teclas | Ação |
| --- | --- |
| Ctrl+T / Ctrl+W | Abrir ou fechar uma aba |
| ⌘N | Nova janela |
| Ctrl+Tab / Ctrl+Shift+Tab | Próxima aba ou aba anterior |
| Ctrl+L | Editar o endereço |
| Ctrl+F / F3 | Filtrar a pasta atual |
| ⇧⌘F | Pesquisar arquivos |
| Ctrl+X / Ctrl+C / Ctrl+V | Recortar, copiar e colar |
| Ctrl+Z | Desfazer a última operação |
| Ctrl+A | Selecionar tudo |
| F2 | Renomear |
| Espaço | Visualização Rápida |
| ⌘D | Duplicar |
| ⌃⌘A | Criar atalho |
| Shift+1 a Shift+0 | Executar as macros 1 a 10 |
| Del (Fn+⌫) | Excluir a seleção |
| Enter / Backspace | Abrir o item ou voltar |
| Option+← / → / ↑ | Voltar, avançar ou subir |
| F5 / Ctrl+R | Atualizar |
| Ctrl+Shift+N | Nova pasta |
| Option+Enter | Propriedades |
| Ctrl++ / Ctrl+- | Aumentar ou diminuir as fontes |
| ⌘ , | Opções |

## Parte da suíte My

O My Explorer faz parte da suíte My: quatro aplicativos para macOS simples e diretos, com os menus e os atalhos de sempre.

- **My Explorer** (este repositório): gerenciador de arquivos.
- **[My Notepad](https://github.com/leoars/My-Notepad)**: editor de texto simples. Com ele instalado, o duplo clique em um arquivo .txt abre o texto no My Notepad, e o menu de contexto ganha **Editar com o My Notepad**.
- **[My Paint](https://github.com/leoars/my-paint)**: editor de imagens simples. Com ele instalado, o menu de contexto das imagens ganha **Editar com o My Paint**.
- **[My Calc](https://github.com/leoars/my-calc)**: calculadora simples.
- **[My Suite](https://github.com/leoars/my-suite)**: o instalador que reúne os quatro aplicativos, com a escolha de quais instalar.

## Instalar a partir do código-fonte

É preciso um Mac com macOS 14 ou posterior e Xcode com Swift 6. Abra o Terminal na pasta que contém `Package.swift` e execute os dois comandos abaixo. Para gerar um aplicativo universal para Apple Silicon e Intel, defina `MY_EXPLORER_ARCHITECTURES='arm64 x86_64'` antes do comando de build.

```sh
bash scripts/build-app.sh release
open "dist/My Explorer.app"
```

Para instalar, feche o aplicativo e copie `dist/My Explorer.app` para Aplicativos. Você também pode abrir `Package.swift` no Xcode. O build local usa assinatura ad hoc por padrão.

## Testar e contribuir

Execute os testes do Swift e, em uma sessão gráfica desbloqueada, os testes de interface. Para relatar um problema, informe o macOS, a arquitetura do Mac, as etapas de reprodução e o resultado esperado. Use arquivos de exemplo.

```sh
swift test
bash scripts/smoke-test.sh
```

Distribuído sob a [licença Apache 2.0](LICENSE). As atribuições das bibliotecas incluídas estão nos [avisos de terceiros](THIRD_PARTY_NOTICES.md).
