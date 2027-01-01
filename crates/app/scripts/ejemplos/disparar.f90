! El objeto es el molde y no se ve. Con el ratón o con la E sale una copia volando.
subroutine al_empezar(yo)
  use edilpir
  integer, intent(in) :: yo
  real, pointer :: m(:)
  m => memoria(yo)
  if (m(1) == 0) call mostrar(yo, .false.)
end subroutine

subroutine al_actualizar(yo, segundos)
  use edilpir
  integer, intent(in) :: yo
  real, intent(in) :: segundos
  real, pointer :: m(:)
  type(punto) :: p, g
  integer :: bala

  m => memoria(yo)
  if (m(1) == 0) then
    if (.not. tecla_pulsada(BOTON) .and. .not. tecla_pulsada('E')) return
    bala = copiar(yo)
    m => memoria(bala)
    m(1) = 1
    p = posicion(jugador())
    g = giro(jugador())
    call poner(bala, p%x, p%y, p%z)
    call poner_giro(bala, 0.0, g%y, 0.0)
    call mostrar(bala, .true.)
    call sonar(660.0, 0.08)
    return
  end if
  call avanzar(yo, 12 * segundos)
  m(2) = m(2) + segundos
  if (m(2) > 2) call borrar(yo)
end subroutine
